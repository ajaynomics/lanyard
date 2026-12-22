// The agent's screen: Rails' websocket upgrade at /v1/conversations/:id/screen,
// carried by the real sidecar, bridge and relay to a stand-in websockify on
// the stand-in Sprite's loopback.
import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { createServer as createTcpServer, connect } from 'node:net';
import { createServer } from '../server.mjs';
import { logOnFailure, spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir, eventually } from './processes.mjs';
import { BACKGROUND_CONTEXT as context } from '@earendil-works/chord/context';
import { digest } from '../state.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { tuneSpritesBridges } from '../computers.mjs';

const SIDECAR_TOKEN = 'sidecar-token-0123456789';

// websockify's part: answer the upgrade, then echo.
async function fakeWebsockify() {
  const seen = { requests: [], connections: 0 };
  const server = createTcpServer(socket => {
    seen.connections++;
    let buffer = '', upgraded = false;
    socket.on('data', chunk => {
      if (upgraded) return void socket.write(chunk);
      buffer += chunk;
      const end = buffer.indexOf('\r\n\r\n');
      if (end < 0) return;
      seen.requests.push(buffer.slice(0, end));
      upgraded = true;
      socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n');
      if (buffer.length > end + 4) socket.write(buffer.slice(end + 4));
    });
    socket.on('error', () => {});
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  return { seen, port: server.address().port, close: () => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); }) };
}

function spritesEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

// A raw websocket upgrade, as Rails sends it. Resolves with the socket and
// everything read once the response's head has arrived or the socket closed.
function upgrade(port, path, { token = SIDECAR_TOKEN } = {}) {
  return new Promise(resolve => {
    const socket = connect(port, '127.0.0.1', () => socket.write(`GET ${path} HTTP/1.1\r\nHost: sidecar.local\r\n` +
      `${token ? `Authorization: Bearer ${token}\r\n` : ''}Upgrade: websocket\r\nConnection: Upgrade\r\n` +
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'));
    let got = '';
    const done = () => resolve({ socket, got });
    socket.on('data', data => { got += data; if (got.includes('\r\n\r\n')) done(); });
    socket.on('close', done);
    socket.on('error', () => {});
  });
}

async function guestSsh(websockify, sshPort) {
  const dir = await privateDir('omakase-screen-ssh-');
  const ring = join(dir, 'agents', 'agent-1');
  const identity = join(ring, 'id_ed25519');
  const known = join(ring, 'known_hosts');
  const host = 'homeserver', user = 'jordan';
  await mkdir(ring, { recursive: true, mode: 0o700 });
  await writeFile(identity, 'not an SSH key', { mode: 0o600 });
  const alias = `pi-env-${host}${sshPort === undefined ? '' : `:${sshPort}`}`;
  const pinned = `${alias} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH\n`;
  await writeFile(known, pinned, { mode: 0o600 });
  const trace = join(dir, 'attempts');
  await writeFile(trace, '');
  const ssh = join(dir, 'ssh');
  // The stand-in accepts only the pinned, per-agent stdio pipe to this fake guest's one loopback port.
  await writeFile(ssh, String.raw`#!${process.execPath}
const { appendFileSync, readFileSync } = require('node:fs');
const { connect } = require('node:net');
const args = process.argv.slice(2).map(arg => arg.replaceAll('"', ''));
appendFileSync(${JSON.stringify(trace)}, 'attempt\n');
const after = flag => args[args.indexOf(flag) + 1];
if (!args.includes('StrictHostKeyChecking=yes') || !args.includes(${JSON.stringify(`HostKeyAlias=${alias}`)}) ||
    !(args.includes(${JSON.stringify(`IdentityFile=${identity}`)}) || after('-i') === ${JSON.stringify(identity)}) ||
    !args.includes(${JSON.stringify(`UserKnownHostsFile=${known}`)}) || readFileSync(${JSON.stringify(known)}, 'utf8') !== ${JSON.stringify(pinned)} ||
    after('-l') !== ${JSON.stringify(user)} || after('-p') !== ${JSON.stringify(String(sshPort ?? 22))} ||
    after('-W') !== ${JSON.stringify(`127.0.0.1:${websockify.port}`)} ||
    args.at(-1) !== ${JSON.stringify(host)}) process.exit(255);
const socket = connect(${websockify.port}, '127.0.0.1');
process.stdin.pipe(socket);
socket.pipe(process.stdout);
socket.on('error', () => process.exit(1));
socket.on('close', () => process.exit(0));
`, { mode: 0o700 });
  return { config: { dir, ssh }, target: { host, user, folder: '/srv/work', keyring: 'agent-1', ...(sshPort === undefined ? {} : { port: sshPort }) },
    attempts: async () => (await readFile(trace, 'utf8')).trim().split('\n').filter(Boolean).length };
}

for (const sshPort of [undefined, 2222]) test(`the guest relay pins SSH port ${sshPort ?? 22} separately from its loopback screen port`, { timeout: 15000 }, async t => {
  let conversationId;
  let enabled = true;
  let wrongThread = false;
  const f = await setup(t, { guest: true, sshPort, grant: (scope, guest) => {
    if (enabled && scope.sshScreen === true) return { sshScreen: { ssh: guest.target, display: ':2', port: guest.port,
      conversationId: wrongThread ? '999999' : conversationId } };
    if (!enabled && scope.retainedBrowser === true) return { retainedBrowser: { prefix: 'ss-b6', conversationId } };
    return {};
  } });
  conversationId = String(f.id);
  const guestPath = f.path.replace('computer=ss-b6', 'sshScreen=true');
  const target = { ssh: f.guest.target, display: ':2', port: f.guest.port, conversationId };
  const binding = digest(sshPort === undefined ? target : ['ssh-endpoint', target]);
  const path = `${guestPath}&screenBinding=${binding}`;
  if (sshPort !== undefined) assert.match((await upgrade(f.port, `${guestPath}&screenBinding=${digest(target)}`)).got,
    /^HTTP\/1.1 404/, 'an old relay binding must not open a different SSH endpoint');
  assert.match((await upgrade(f.port, guestPath)).got, /^HTTP\/1.1 422/, 'a guest upgrade must bind to the target Rails opened');
  assert.match((await upgrade(f.port, `${guestPath}&screenBinding=${digest({ ...target, display: ':3' })}`)).got,
    /^HTTP\/1.1 404/, 'a different target under the same conversation does not open SSH');
  const opened = await upgrade(f.port, path);
  t.after(() => opened.socket.destroy());
  assert.match(opened.got, /^HTTP\/1.1 101/, 'a live SSH screen grant opens the guest, not a Sprite');
  assert.equal(await f.guest.attempts(), 1, 'used one dedicated SSH pipe');
  assert.match(f.websockify.seen.requests[0], /^GET \/websockify HTTP\/1.1\r\n/);
  assert.doesNotMatch(f.websockify.seen.requests[0], /authorization/i);
  const echoed = await new Promise(resolve => { opened.socket.once('data', data => resolve(String(data))); opened.socket.write('guest pixels'); });
  assert.equal(echoed, 'guest pixels');
  opened.socket.destroy();

  wrongThread = true;
  assert.match((await upgrade(f.port, path)).got, /^HTTP\/1.1 404/);
  enabled = false;
  assert.match((await upgrade(f.port, path)).got, /^HTTP\/1.1 404/, 'no retained fallback for a revoked guest grant');
  assert.equal(await f.guest.attempts(), 1, 'neither denial reaches SSH');
  assert.deepEqual(f.api.log, [], 'no Sprite lookup, wake or create');
});

test('visit_website refuses an opted-in guest and does not touch SSH, a retained Sprite, or Rails tools', async t => {
  const url = 'https://example.test/';
  const visit = () => message(call('visit_website', { url }), { stopReason: 'toolUse' });
  const f = await setup(t, { guest: true, responses: [visit(), message('Done'), visit(), message('Still done')],
    grant: scope => scope.browserUse === true ? { sshScreenSelected: true } : {} });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  // The second request carries an old retained definition. Rails has already moved the screen.
  for (const [requestId, flags] of Object.entries({ current: { sshScreen: { display: ':2', port: f.guest.port } },
    stale: { retainedBrowser: true } })) {
    const submitted = await f.runtime.submit(f.id, { ...scope, requestId, content: 'Visit this page',
      definition: definition({ computer: { provider: 'ssh', ...f.guest.target, ...flags } }) });
    assert.equal((await (await f.runtime.harness.submission(submitted.id, context)).wait(context)).status, 'done');
  }
  const { entries } = await f.runtime.entries(f.id, scope);
  const visits = entries.filter(entry => entry.role === 'toolResult');
  assert.equal(visits.length, 2);
  assert.ok(visits.every(entry => JSON.stringify(entry).includes("This machine's browser-user launcher isn't set up.")));
  assert.equal(await f.guest.attempts(), 0);
  assert.deepEqual(f.api.log, []);
  assert.deepEqual(f.rails.calls, []);
});

// `grant` adds to Rails' answer what it grants beyond admission (Sidecar::AccessesController).
async function setup(t, { grant = () => ({}), guest = false, sshPort, responses = [message('hi')], guestFiles = false } = {}) {
  const root = await privateDir('omakase-screen-');
  const websockify = await fakeWebsockify();
  const api = await spritesStandIn(root, { relayArgs: ['--screen-port', String(websockify.port)], guestFiles });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(tuneSpritesBridges({ keepAliveMs: '100' }));
  const cwd = await privateDir('omakase-screen-bot-');
  const machine = guest ? { ...await guestSsh(websockify, sshPort), port: websockify.port } : undefined;
  const rails = railsStandIn();
  const app = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: SIDECAR_TOKEN, railsToken: 'rails-token-0123456789',
    sprites: { token: api.token, image: api.image }, ssh: machine?.config }, {
    ...scriptedProvider(responses), authorize: async scope => ({ actorId: scope.actorId, workspaceId: scope.workspaceId, allowed: true, cwd, ...grant(scope, machine) }),
    invoke: rails.invoke, onComputerLog: logOnFailure(t) });
  const { port } = await app.listen(0);
  t.after(async () => { await app.close(); await api.close(); await websockify.close(); });
  const { id } = await app.runtime.create({ actorId: 'alice', workspaceId: 'one', requestId: 'create' });
  const path = `/v1/conversations/${id}/screen?actorId=alice&workspaceId=one&computer=ss-b6`;
  return { api, websockify, port, id, path, name: `ss-b6-c${id}`, guest: machine, rails, runtime: app.runtime };
}

test('the screen pipe needs the bearer and the owner, wakes the Sprite, rewrites the path, pipes bytes and keeps the Sprite awake while open', async t => {
  const f = await setup(t);

  assert.match((await upgrade(f.port, f.path, { token: null })).got, /^HTTP\/1.1 401/);
  assert.match((await upgrade(f.port, f.path.replace('actorId=alice', 'actorId=mallory'))).got, /^HTTP\/1.1 404/);
  assert.match((await upgrade(f.port, f.path.replace('computer=ss-b6', 'computer=Bad'))).got, /^HTTP\/1.1 422/);
  assert.equal(f.api.sprites.size, 0, 'nothing woken for a refused request');

  // The first open creates the agent's Sprite.
  const first = await upgrade(f.port, f.path);
  assert.match(first.got, /^HTTP\/1.1 101/);
  const [request] = f.websockify.seen.requests;
  assert.match(request, /^GET \/websockify HTTP\/1.1\r\n/);
  assert.doesNotMatch(request, /authorization/i);
  assert.match(request, /Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==/);
  const echoed = await new Promise(resolve => { first.socket.once('data', data => resolve(String(data))); first.socket.write('pixels'); });
  assert.equal(echoed, 'pixels');

  // While open, the bridge looks the Sprite up, which keeps it awake. Counted
  // as they come, not within a fixed time: on a busy machine the bridge's
  // timer and its requests run late, but they still run.
  const lookups = () => f.api.log.filter(line => line === `GET /v1/sprites/${f.name}`).length;
  const before = lookups();
  assert.ok(await eventually(() => lookups() >= before + 3), `kept awake (${before} -> ${lookups()})`);
  first.socket.destroy();
  assert.ok(await eventually(() => f.api.connections() === 0), 'closes the pipe to the Sprite');

  // A stopped Sprite is woken by opening its screen.
  await f.api.stop(f.name);
  const again = await upgrade(f.port, f.path);
  assert.match(again.got, /^HTTP\/1.1 101/);
  assert.equal(f.api.log.filter(line => line === `POST /v1/sprites/${f.name}/start`).length, 1);
  assert.equal(f.api.log.filter(line => line === 'POST /v1/sprites').length, 1);
  again.socket.destroy();
});

// The screen may be opened before the agent's first message, so it may make the
// Sprite: Rails sends the agent's size with the prefix, as in a definition.
test('a screen opened first makes the Sprite at the size Rails sends; a malformed size is refused', async t => {
  const f = await setup(t);

  assert.match((await upgrade(f.port, `${f.path}&size=4,8192`)).got, /^HTTP\/1.1 422/);
  assert.equal(f.api.sprites.size, 0, 'nothing made for a refused request');

  const opened = await upgrade(f.port, `${f.path}&size=4,8192,16384`);
  assert.match(opened.got, /^HTTP\/1.1 101/);
  const { vcpu, mem_mib, disk_mib } = f.api.sprites.get(f.name).created;
  assert.deepEqual({ vcpu, mem_mib, disk_mib }, { vcpu: 4, mem_mib: 8192, disk_mib: 16384 });
  assert.equal(f.api.sprites.get(f.name).created.idle_stop_after, '0', 'never asleep for idleness, unsaid');
  opened.socket.destroy();
});

// A self-serve agent's (idleStop=true, Computer#self_serve?) is made to sleep when idle.
test('a screen opened first for a self-serve agent makes a Sprite that sleeps when idle', async t => {
  const f = await setup(t);
  assert.match((await upgrade(f.port, `${f.path}&idleStop=yes`)).got, /^HTTP\/1.1 422/);
  assert.equal(f.api.sprites.size, 0, 'nothing made for a refused request');

  const opened = await upgrade(f.port, `${f.path}&idleStop=true`);
  assert.match(opened.got, /^HTTP\/1.1 101/);
  assert.equal(f.api.sprites.get(f.name).created.idle_stop_after, '15m');
  opened.socket.destroy();
});

// Opening the screen is a start like any other: a Sprite it starts gets this
// sidecar's guest files, unless Rails says its computer keeps its image.
test('a screen that starts a Sprite brings its guest files up to date, unless Rails says its image is kept', async t => {
  const f = await setup(t, { guestFiles: true });
  const version = () => f.api.sprites.get(f.name).files.get('/opt/agent/.guest-version')?.content.toString('utf8');
  assert.match((await upgrade(f.port, `${f.path}&keepImage=yes`)).got, /^HTTP\/1.1 422/);
  assert.match((await upgrade(f.port, `${f.path}&keepImage=false`)).got, /^HTTP\/1.1 422/, 'unsaid is false for an ordinary screen');
  assert.equal(f.api.sprites.size, 0, 'nothing made for a refused request');

  const kept = await upgrade(f.port, `${f.path}&keepImage=true`);
  assert.match(kept.got, /^HTTP\/1.1 101/);
  kept.socket.destroy();
  assert.equal(version(), undefined, 'made, and its files left as its image has them');

  await f.api.stop(f.name);
  const opened = await upgrade(f.port, f.path);
  assert.match(opened.got, /^HTTP\/1.1 101/);
  opened.socket.destroy();
  assert.match(version(), /^[0-9a-f]{64}\n$/);
});

test('a Sprite whose disk is in cold storage is reported as cold without waking it, and opening its screen brings it back', async t => {
  const f = await setup(t);
  const query = 'actorId=alice&workspaceId=one&computer=ss-b6';
  const ask = async (q = query, token = SIDECAR_TOKEN) => {
    const response = await fetch(`http://127.0.0.1:${f.port}/v1/conversations/${f.id}/computer?${q}`, { headers: token ? { authorization: `Bearer ${token}` } : {} });
    return { status: response.status, body: await response.json() };
  };
  const calls = pattern => f.api.log.filter(line => pattern.test(line)).length;

  // An agent's first screen: there is no Sprite yet, so nothing to bring back.
  assert.deepEqual(await ask(), { status: 200, body: { waking: null, state: 'missing', image: null, lastActiveAt: null } });
  assert.equal(f.api.sprites.size, 0, 'a lookup creates nothing');

  const running = await upgrade(f.port, f.path);
  running.socket.destroy();
  assert.deepEqual((await ask()).body, { waking: null, state: 'running', image: f.api.image, lastActiveAt: null });
  await f.api.stop(f.name);
  assert.deepEqual((await ask()).body, { waking: null, state: 'stopped', image: f.api.image, lastActiveAt: null }, 'stopped is not cold');

  await f.api.cold(f.name);
  const starts = () => calls(new RegExp(`^POST /v1/sprites/${f.name}/start$`));
  const before = starts();
  assert.deepEqual(await ask(), { status: 200, body: { waking: 'cold', state: 'cold', image: f.api.image, lastActiveAt: null } });
  assert.equal(starts(), before, 'a lookup wakes nothing');

  // The same start that wakes a stopped Sprite brings the disk back.
  const woken = await upgrade(f.port, f.path);
  assert.match(woken.got, /^HTTP\/1.1 101/);
  assert.equal(starts(), before + 1);
  assert.equal(f.api.sprites.get(f.name).state, 'running');
  assert.deepEqual((await ask()).body, { waking: null, state: 'running', image: f.api.image, lastActiveAt: null });
  woken.socket.destroy();

  assert.equal((await ask(query, null)).status, 401);
  assert.equal((await ask(query.replace('alice', 'mallory'))).status, 404);
  assert.equal((await ask(query.replace('ss-b6', 'Bad'))).status, 422);
});

// An SSH computer, either kind, keeps the conversation's Sprite for its screen
// (docs/computers.md, "A screen beside SSH"). Rails sends no prefix; the
// sidecar asks Rails for the Sprite's name, and Rails' grant alone opens it.
test('a screen beside SSH opens the existing Sprite Rails grants, with or without an install-managed machine, and nothing else', async t => {
  let granted = true;
  const f = await setup(t, { grant: scope => granted && scope.retainedBrowser === true
    ? { retainedBrowser: { prefix: 'ss-b6', conversationId: scope.conversationId } } : {} });
  const beside = f.path.replace('&computer=ss-b6', '');
  (await upgrade(f.port, f.path)).socket.destroy();
  assert.ok(await eventually(() => f.api.connections() === 0));

  const opened = await upgrade(f.port, beside);
  assert.match(opened.got, /^HTTP\/1.1 101/);
  opened.socket.destroy();

  granted = false;
  assert.match((await upgrade(f.port, beside)).got, /^HTTP\/1.1 404/, 'nothing without the grant');
});

// A screen beside SSH reaches its Sprite as it is, never made: one it starts
// gets the guest files only when Rails says, either way, that its image is not kept.
test('a screen beside SSH that starts its old Sprite brings its guest files only when Rails says its image is not kept', async t => {
  const f = await setup(t, { guestFiles: true, grant: scope => scope.retainedBrowser === true
    ? { retainedBrowser: { prefix: 'ss-b6', conversationId: scope.conversationId } } : {} });
  const beside = f.path.replace('&computer=ss-b6', '');
  const version = () => f.api.sprites.get(f.name).files.get('/opt/agent/.guest-version')?.content.toString('utf8');
  // As before: its bridge fails, and the socket closes unanswered.
  assert.doesNotMatch((await upgrade(f.port, `${beside}&keepImage=false`)).got, /^HTTP\/1.1 101/);
  assert.equal(f.api.sprites.size, 0, 'a missing one is not made');
  assert.ok(!f.api.log.includes('POST /v1/sprites'));
  assert.match((await upgrade(f.port, `${beside}&keepImage=yes`)).got, /^HTTP\/1.1 422/);

  (await upgrade(f.port, f.path.replace('&computer=ss-b6', '&computer=ss-b6&keepImage=true'))).socket.destroy();
  for (const keepImage of [undefined, 'true', 'false']) {
    await f.api.stop(f.name);
    const mark = f.api.log.length;
    const opened = await upgrade(f.port, keepImage ? `${beside}&keepImage=${keepImage}` : beside);
    assert.match(opened.got, /^HTTP\/1.1 101/);
    opened.socket.destroy();
    const restarts = f.api.log.slice(mark).filter(line => line === `POST /v1/sprites/${f.name}/stop`).length;
    if (keepImage === 'false') {
      assert.match(version(), /^[0-9a-f]{64}\n$/);
      assert.equal(restarts, 1);
    } else {
      assert.equal(version(), undefined, `keepImage ${keepImage}: left as its image made it`);
      assert.equal(restarts, 0);
    }
  }
});

test('the relay refuses a screen connection without the secret', async t => {
  const f = await setup(t);
  const opened = await upgrade(f.port, f.path);
  opened.socket.destroy();
  const before = f.websockify.seen.connections;
  const { port } = f.api.sprites.get(f.name);
  const answer = await new Promise(resolve => {
    const socket = connect(port, '127.0.0.1', () => socket.write(`AGENT-SCREEN ${'0'.repeat(64)}\r\nGET /websockify HTTP/1.1\r\n\r\n`));
    let got = '';
    socket.on('data', data => { got += data; });
    socket.on('close', () => resolve(got));
    socket.on('error', () => {});
  });
  assert.equal(answer, '');
  assert.equal(f.websockify.seen.connections, before, 'websockify never reached');
});

test('a deleted agent\'s Sprite is deleted with its disk, by Rails with the bearer and the owner, and deleting it again is fine', async t => {
  const f = await setup(t);
  const query = 'actorId=alice&workspaceId=one&computer=ss-b6';
  let lastFetch = null;
  t.after(() => {
    if (!t.passed) t.diagnostic(`screen DELETE context: port=${f.port} last=${JSON.stringify(lastFetch)}`);
  });
  const remove = async (q = query, token = SIDECAR_TOKEN) => {
    const url = `http://127.0.0.1:${f.port}/v1/conversations/${f.id}/computer?${q}`;
    lastFetch = { url, error: null };
    try {
      const response = await fetch(url, { method: 'DELETE', headers: token ? { authorization: `Bearer ${token}` } : {} });
      lastFetch = { url, status: response.status };
      return { status: response.status, body: await response.json() };
    } catch (error) {
      lastFetch = { url, error: error.message, causeCode: error.cause?.code ?? null, causeMessage: error.cause?.message ?? null };
      throw error;
    }
  };
  const running = await upgrade(f.port, f.path);
  running.socket.destroy();
  assert.ok(f.api.sprites.has(f.name));

  assert.equal((await remove(query, null)).status, 401);
  assert.equal((await remove(query.replace('actorId=alice', 'actorId=mallory'))).status, 404);
  assert.equal((await remove(query.replace('computer=ss-b6', 'computer=Bad'))).status, 422);
  assert.ok(f.api.sprites.has(f.name), 'a refused request deletes nothing');

  assert.deepEqual(await remove(), { status: 200, body: { removed: true } });
  assert.equal(f.api.sprites.has(f.name), false);
  assert.equal(f.api.log.filter(line => line === `DELETE /v1/sprites/${f.name}`).length, 1);
  assert.deepEqual(await remove(), { status: 200, body: { removed: true } }, 'already gone');
  assert.equal(f.api.log.filter(line => line === 'POST /v1/sprites').length, 1, 'nothing made it again');
});
