// A stand-in for a Sprites API on loopback, for the parts the bridge uses: look
// up, create, start and stop a sprite (and, as a platform's cold storage does,
// move a stopped one's disk away: state "cold", brought back by the same
// start), and its guest health. "Booting" a
// sprite runs the real agent/sprite-relay.mjs on this machine with the
// create-time env, and the real agent/guest/spawner.mjs with HOME the sprite's
// directory and the packaged pi-env daemon, behind a counting TCP pass-through
// that stands for the sprite's private address, or reached through the
// platform's own connection (GET /v2/sprites/{name}/connect). Both run as this machine's
// user. No platform, network or cost.
//
// With `guestFiles`, it also writes and reads a sprite's files as the
// platform does (POST /v1/sprites/{name}/files:batch, GET .../files?path=),
// kept in `files`, a Map of path to { content, mode, owner } that outlives a
// stop; `failWrite(name, path)`, when it answers true, fails that write as
// the platform's 500 scp_write_failed, after the batch's earlier files were
// written. `batches` lists each call's paths. Without it those routes are
// missing, as before. A sprite's relay starts with the key in its
// environment file (/etc/sprite/environment) once it has one, as the guest's
// does at each start, else with the one it was made with.
import { createServer, STATUS_CODES } from 'node:http';
import { createServer as createTcpServer, connect } from 'node:net';
import { spawn } from 'node:child_process';
import { mkdir, rm } from 'node:fs/promises';
import { join, dirname } from 'node:path';
import { tmpdir } from 'node:os';
import { randomBytes } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { localDaemon } from '@earendil-works/pi-env';

const RELAY = join(dirname(fileURLToPath(import.meta.url)), '..', 'sprite-relay.mjs');
const SPAWNER = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest', 'spawner.mjs');
// CI runs the tests as root, which the relay and spawner refuse on a Sprite.
const AS_ROOT = process.getuid?.() === 0 ? ['--allow-root'] : [];
// A Sprite's image has node on its PATH, in /usr/bin; this machine's may be
// elsewhere (CI's is in /usr/local/bin), so the guest's PATH starts with it.
const PATH = [...new Set([dirname(process.execPath), '/usr/bin', '/bin'])].join(':');
const FILE_FIELDS = new Set(['path', 'content_b64', 'content_text', 'mode', 'owner']);
const ENVIRONMENT = '/etc/sprite/environment';
const FIELDS = new Set(['name', 'image', 'port', 'env', 'host_aliases', 'files', 'vcpu', 'mem_mib', 'disk_mib', 'pids_limit', 'idle_stop_after', 'idle_destroy_after']);

// `awake`: the scope's awake cap; creating or starting one more answers 429
// scope_capacity_exceeded, as the platform does. `refuse(name)`, when it
// answers true, refuses to create that one as a scope's name rule does: 403
// scope_violation. `unhealthy(name)`, while it answers true, keeps that
// one's guest from saying it is running, as a slow first boot does. `guestEnv`: more of the
// relay's environment; `relayArgs`, its arguments (where its screen and desk
// listen, in tests: --screen-port, --desk-port); `spawnerEnv`, more of the
// spawner's environment; `browserEnv`, when given, a second spawner's, the
// screen's script-only one (SPRITE_SPAWN_SCRIPTS, SPRITE_CDP_TOKEN), with
// `browserArgs` (--cdp-port), which the relay's AGENT-BROWSER reaches. `front(name)`, what that one's
// private address does from its next start: 'relays' (the default); 'drops',
// a listener whose accept queue is full, so the kernel drops each connection
// unanswered, as on a loaded host (#764); 'refuses', where nothing listens; or
// 'holds', which takes a connection and says nothing, as does the platform's
// connect to it.
export async function spritesStandIn(root, { token = 'synthetic-sprites-token', image = 'registry.example/acme/durable-assistants-agent:test', awake = Infinity, refuse = () => false, unhealthy = () => false, lookup = () => {}, guestEnv = {}, relayArgs = [], spawnerEnv = {}, browserEnv, browserArgs = [], guestFiles = false, front: frontOf = () => 'relays' } = {}) {
  const sprites = new Map(), log = [], open = new Set(), approved = new Set([image]);
  let dropped, held;
  const elsewhere = { refuses: async () => REFUSED, drops: async () => (await (dropped ??= fullQueue())).port, holds: async () => (await (held ??= silent())).port };
  // Connections made to a sprite's private address, not through the platform.
  let direct = 0;
  const fileState = { failWrite: () => false, failRebase: () => false, failRebaseWith: () => null, failStop: () => false, failStart: () => false }, batches = [];
  const full = () => [...sprites.values()].filter(sprite => sprite.state === 'running').length >= awake;
  const homeOf = name => join(root, name, 'home');

  // A boot that fails leaves nothing running and says so: the handlers answer
  // it 500 start_failed, as the platform does.
  async function boot(sprite) {
    const started = [];
    try {
      await booting(sprite, started);
    } catch (error) {
      await Promise.all(started.map(child => child.exitCode !== null || child.signalCode !== null ? null : new Promise(gone => {
        child.once('exit', gone);
        child.kill('SIGKILL');
      })));
      throw new StartFailed(error.message);
    }
  }

  async function booting(sprite, started) {
    await mkdir(homeOf(sprite.name), { recursive: true });
    // A Unix socket's path is short (108 bytes), so in the temp directory itself.
    const socket = join(tmpdir(), `spawn-${randomBytes(6).toString('hex')}.sock`);
    const spawner = spawn(process.execPath, [SPAWNER, ...AS_ROOT, '--pi-env', localDaemon()], {
      env: { PATH, HOME: homeOf(sprite.name), ...spawnerEnv, SPRITE_SPAWN_SOCKET: socket },
      stdio: ['ignore', 'pipe', 'inherit']
    });
    started.push(spawner);
    await listening(spawner, /spawner listening/);
    let browser, browserSocket;
    if (browserEnv) {
      browserSocket = join(tmpdir(), `browser-${randomBytes(6).toString('hex')}.sock`);
      browser = spawn(process.execPath, [SPAWNER, ...AS_ROOT, ...browserArgs], {
        env: { PATH, HOME: homeOf(sprite.name), USER: 'browser', ...browserEnv, SPRITE_SPAWN_SOCKET: browserSocket },
        stdio: ['ignore', 'pipe', 'inherit']
      });
      started.push(browser);
      await listening(browser, /spawner listening/);
    }
    const key = sprite.files.get(ENVIRONMENT)?.content.toString('utf8').match(/^export SPRITE_RELAY_SECRET='([0-9a-f]+)'$/m)?.[1];
    const relay = spawn(process.execPath, [RELAY, ...AS_ROOT, ...relayArgs], {
      env: { PATH, ...guestEnv, ...sprite.env, ...(key ? { SPRITE_RELAY_SECRET: key } : {}), SPRITE_SPAWN_SOCKET: socket, PORT: '0',
        ...(browserSocket ? { SPRITE_BROWSER_SOCKET: browserSocket } : {}) },
      stdio: ['ignore', 'pipe', 'inherit']
    });
    started.push(relay);
    const relayPort = Number((await listening(relay, /listening on (\d+)/))[1]);
    // The sprite's "private address": counts live connections.
    const front = createTcpServer(socket => {
      direct += 1;
      const back = connect(relayPort, '127.0.0.1');
      open.add(socket);
      socket.pipe(back).pipe(socket);
      const done = () => { open.delete(socket); socket.destroy(); back.destroy(); };
      socket.on('close', done); back.on('close', done); socket.on('error', done); back.on('error', done);
    });
    await new Promise(resolve => front.listen(0, '127.0.0.1', resolve));
    const port = frontOf(sprite.name) === 'relays' ? front.address().port : await elsewhere[frontOf(sprite.name)]();
    Object.assign(sprite, { state: 'running', relay, spawner, socket, browser, browserSocket, front, relayPort, ip: '127.0.0.1', port });
  }
  // Starts asked for at once share one boot, as the platform's do.
  const start = sprite => sprite.booting ??= boot(sprite).finally(() => { sprite.booting = undefined; });

  async function halt(sprite, state = 'stopped') {
    sprite.relay?.kill('SIGKILL');
    sprite.spawner?.kill('SIGKILL');
    sprite.browser?.kill('SIGKILL');
    if (sprite.socket) await rm(sprite.socket, { force: true });
    if (sprite.browserSocket) await rm(sprite.browserSocket, { force: true });
    for (const socket of open) socket.destroy();
    await new Promise(resolve => sprite.front ? sprite.front.close(resolve) : resolve());
    Object.assign(sprite, { state, relay: undefined, spawner: undefined, socket: undefined, browser: undefined, browserSocket: undefined, front: undefined, relayPort: undefined, ip: undefined, port: undefined });
  }

  const row = sprite => ({ name: sprite.name, state: sprite.state, ip: sprite.ip, port: sprite.port, image: sprite.image, mem_mib: sprite.mem_mib,
    ...(sprite.last_active_at ? { last_active_at: sprite.last_active_at } : {}) });
  const server = createServer(async (request, response) => {
    const reply = (status, body) => void response.writeHead(status, { 'Content-Type': 'application/json' }).end(JSON.stringify(body));
    try {
      await answer(request, reply, response);
    } catch (error) {
      if (response.headersSent) return void response.destroy(error);
      reply(500, { error: error instanceof StartFailed ? 'start_failed' : 'stand_in_failed', message: error.message });
    }
  });
  async function answer(request, reply, response) {
    const url = new URL(request.url, 'http://stand-in');
    log.push(`${request.method} ${url.pathname}`);
    if (request.headers.authorization !== `Bearer ${token}`) return reply(401, { code: 'bad_token' });
    const [, , , name, action] = url.pathname.split('/');
    if (request.method === 'GET' && url.pathname === '/v1/images/digest') {
      const wanted = url.searchParams.get('image') ?? '';
      if (!wanted) return reply(400, { error: 'missing_image', message: 'image name required' });
      if (!approved.has(wanted)) return reply(404, { error: 'image_not_found', message: `image ${wanted} not cached` });
      return reply(200, { image: wanted, digest: 'sha256:standin' });
    }
    if (request.method === 'POST' && url.pathname === '/v1/sprites') {
      const body = JSON.parse(await text(request));
      if (Object.keys(body).some(key => !FIELDS.has(key))) return reply(400, { code: 'bad_json' });
      if (!approved.has(body.image)) return reply(403, { code: 'network_policy_not_approved' });
      if (refuse(body.name)) return reply(403, { code: 'scope_violation' });
      if (sprites.has(body.name)) return reply(409, { code: 'conflict' });
      if (full()) return reply(429, { code: 'scope_capacity_exceeded' });
      const sprite = { name: body.name, image: body.image, env: body.env ?? {}, created: body, mem_mib: body.mem_mib ?? 256, state: 'starting', files: new Map() };
      sprites.set(body.name, sprite);
      await boot(sprite);
      return reply(201, row(sprite));
    }
    // `lookup` may hold a lookup, as a slow platform or a loaded host does.
    if (request.method === 'GET' && !action) await lookup(name);
    const sprite = sprites.get(name);
    if (!sprite) return reply(404, { code: 'not_found' });
    if (request.method === 'GET' && !action) return reply(200, row(sprite));
    if (request.method === 'GET' && action === 'health') return reply(200, { entrypoint: sprite.state === 'running' && !(await unhealthy(name)) ? 'running' : 'none', ready: true });
    if (request.method === 'POST' && action === 'start') {
      if (sprite.rebaseBroken) return reply(500, { error: 'start_failed', message: 'rebase failed; run rebase again' });
      if (fileState.failStart(name)) return reply(500, { error: 'start_failed', message: 'start refused' });
      if (sprite.state !== 'running' && full()) return reply(429, { code: 'scope_capacity_exceeded' });
      if (sprite.state !== 'running') await start(sprite);
      return reply(200, { state: 'running', ip: sprite.ip });
    }
    if (request.method === 'POST' && action === 'stop') {
      if (fileState.failStop(name)) return reply(500, { error: 'stop_failed', message: 'stop refused' });
      await halt(sprite);
      return reply(200, { state: 'stopped' });
    }
    if (request.method === 'POST' && action === 'rebase') {
      let body;
      try { body = JSON.parse(await text(request)); } catch { return reply(400, { error: 'bad_json', message: 'invalid JSON' }); }
      if (!body || typeof body.image !== 'string' || !body.image) return reply(400, { error: 'bad_json', message: 'image is required' });
      if (sprite.state === 'running') return reply(409, { error: 'sprite_running', message: 'stop the sprite first' });
      const custom = fileState.failRebaseWith(name, body.image);
      if (custom) return reply(custom.status, custom.body);
      if (!approved.has(body.image)) return reply(409, { error: 'image_not_pulled', message: 'image not pulled' });
      if (fileState.failRebase(name)) {
        sprite.rebaseBroken = true;
        return reply(500, { error: 'rebase_failed', message: 'rebase failed' });
      }
      sprite.image = body.image;
      sprite.rebaseBroken = false;
      return reply(200, { name: sprite.name, state: sprite.state, image: sprite.image, image_digest: 'sha256:standin' });
    }
    // As the platform's handleFilesBatch: a stopped sprite is woken; each file
    // is checked and written in turn, so a failure leaves the earlier ones.
    if (guestFiles && request.method === 'POST' && action === 'files:batch') {
      let body;
      try { body = JSON.parse(await text(request)); } catch { return reply(400, { code: 'bad_json' }); }
      if (Object.keys(body).some(key => key !== 'files') || !Array.isArray(body.files) ||
          body.files.some(file => Object.keys(file).some(key => !FILE_FIELDS.has(key)))) return reply(400, { code: 'bad_json' });
      if (body.files.length === 0) return reply(400, { code: 'no_files' });
      if (body.files.length > 64) return reply(400, { code: 'too_many_files' });
      if (sprite.state !== 'running') await start(sprite);
      batches.push({ name, paths: body.files.map(file => file.path) });
      const written = [];
      for (const [i, file] of body.files.entries()) {
        if (typeof file.path !== 'string' || !file.path.startsWith('/') || file.path.includes('..') || /[`;&|$<>*?\n]/.test(file.path))
          return reply(400, { code: 'bad_path', detail: `file[${i}]` });
        if (file.content_b64 && file.content_text) return reply(400, { code: 'ambiguous_content' });
        if (fileState.failWrite(name, file.path)) return reply(500, { code: 'scp_write_failed', detail: `file[${i}] ${file.path}: ssh+write failed` });
        const content = file.content_b64 ? Buffer.from(file.content_b64, 'base64') : Buffer.from(file.content_text ?? '');
        sprite.files.set(file.path, { content, mode: file.mode || 0o644, owner: file.owner || 'root:root' });
        written.push(file.path);
      }
      return reply(200, { written, count: written.length });
    }
    if (guestFiles && request.method === 'GET' && action === 'files') {
      const path = url.searchParams.get('path');
      if (sprite.state !== 'running') await start(sprite);
      const file = sprite.files.get(path);
      if (!file) return reply(500, { code: 'scp_read_failed', detail: `read ${path}: No such file or directory` });
      return reply(200, { path, content_b64: file.content.toString('base64'), size_bytes: file.content.length });
    }
    if (request.method === 'DELETE' && !action) { await halt(sprite); sprites.delete(name); return void response.writeHead(204).end(); }
    reply(404, { code: 'not_found' });
  }
  // As the platform's connect: it wakes the sprite, then the upgraded
  // connection carries raw bytes to its relay, without framing.
  server.on('upgrade', async (request, socket, head) => {
    try {
      await connecting(request, socket, head);
    } catch (error) {
      socket.end(`HTTP/1.1 500 ${STATUS_CODES[500]}\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n` +
        JSON.stringify({ code: error instanceof StartFailed ? 'start_failed' : 'stand_in_failed', message: error.message }));
    }
  });
  async function connecting(request, socket, head) {
    const url = new URL(request.url, 'http://stand-in');
    log.push(`${request.method} ${url.pathname}`);
    const refuse = (status, code) => void socket.end(`HTTP/1.1 ${status} ${STATUS_CODES[status]}\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n${JSON.stringify({ code })}`);
    if (request.headers.authorization !== `Bearer ${token}`) return refuse(401, 'bad_token');
    const [, version, , name, action] = url.pathname.split('/');
    const sprite = sprites.get(name);
    if (version !== 'v2' || action !== 'connect' || !sprite) return refuse(404, 'not_found');
    if (sprite.state !== 'running') await start(sprite);
    if (frontOf(name) === 'holds') return void open.add(socket);
    const back = connect(sprite.relayPort, '127.0.0.1', () => {
      socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: ${request.headers.upgrade}\r\nConnection: Upgrade\r\n\r\n`);
      if (head.length) back.write(head);
      socket.pipe(back).pipe(socket);
    });
    open.add(socket);
    const done = () => { open.delete(socket); socket.destroy(); back.destroy(); };
    socket.on('close', done); back.on('close', done); socket.on('error', done); back.on('error', done);
  }
  await new Promise(done => server.listen(0, '127.0.0.1', done));
  return {
    url: `http://127.0.0.1:${server.address().port}`, token, image, log, sprites, homeOf, batches,
    set failWrite(fail) { fileState.failWrite = fail; },
    set failRebase(fail) { fileState.failRebase = fail; },
    set failRebaseWith(fail) { fileState.failRebaseWith = fail; },
    set failStop(fail) { fileState.failStop = fail; },
    set failStart(fail) { fileState.failStart = fail; },
    setLastActiveAt: (name, value) => { sprites.get(name).last_active_at = value; },
    connections: () => open.size,
    direct: () => direct,
    stop: name => halt(sprites.get(name)),
    // After 14 days stopped, the disk goes to cold storage.
    cold: name => halt(sprites.get(name), 'cold'),
    // An operator's resize on the host, which the platform's API has no call for.
    resize: (name, mib) => { sprites.get(name).mem_mib = mib; },
    // A later image the platform's network policy approves, as a new release's is.
    approve: later => { approved.add(later); },
    unapprove: later => { approved.delete(later); },
    async close() {
      for (const sprite of sprites.values()) await halt(sprite);
      if (dropped) (await dropped).close();
      if (held) (await held).close();
      await new Promise(done => server.close(done)); server.closeAllConnections?.();
    }
  };
}

// Nothing listens on the discard port.
const REFUSED = 9;

// A listener of its own process that never accepts, its queue of one filled
// by two connections, so the kernel answers no further connection: the one
// it drops waits on its retries (#764, 127 s). Writes the port and blocks
// synchronously inside the listen callback, before returning to libuv, so
// libuv's poll phase can never accept a filling connection.
async function fullQueue() {
  const child = spawn(process.execPath, ['-e', "const s = require('node:net').createServer();" +
    "s.listen({ port: 0, host: '127.0.0.1', backlog: 1 }, () => { require('node:fs').writeSync(1, `listening on ${s.address().port}\\n`);" +
    " Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0); });"], { stdio: ['ignore', 'pipe', 'inherit'] });
  const port = Number((await listening(child, /listening on (\d+)/))[1]);
  const queued = await Promise.all([0, 1].map(() => new Promise((resolve, reject) => {
    const socket = connect(port, '127.0.0.1', () => resolve(socket));
    socket.on('error', reject);
  })));
  return { port, close: () => { for (const socket of queued) socket.destroy(); child.kill('SIGKILL'); } };
}

// A listener that takes each connection and says nothing.
async function silent() {
  const taken = new Set();
  const server = createTcpServer(socket => { taken.add(socket); socket.on('error', () => {}); });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  return { port: server.address().port, close: () => { for (const socket of taken) socket.destroy(); server.close(); } };
}

// The match of `pattern` in what the process prints once it listens.
function listening(child, pattern) {
  return new Promise((resolve, reject) => {
    let out = '';
    child.stdout.on('data', data => { out += data; const match = pattern.exec(out); if (match) resolve(match); });
    child.on('exit', (code, signal) => reject(new Error(`${pattern} never printed: it exited with ${signal ? `signal ${signal}` : `code ${code}`}`)));
  });
}

class StartFailed extends Error {}

async function text(request) { const parts = []; for await (const part of request) parts.push(part); return Buffer.concat(parts).toString('utf8'); }

// An onLog for a test: its bridge's and relay's lines are kept, and printed
// under the test only if it fails, so a failure on CI says who broke the
// connection (#764) and a pass prints nothing.
export function logOnFailure(t) {
  const said = [];
  t.after(() => { if (!t.passed) for (const line of said.join('').split('\n').filter(Boolean)) t.diagnostic(line); });
  return text => said.push(String(text));
}
