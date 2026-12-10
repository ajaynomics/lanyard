// Carries one pi-env daemon connection to an agent's Sprite (agent/computers.mjs).
//
//   node sprites-bridge.mjs <sprite> serve --token <hex>
//   node sprites-bridge.mjs <sprite> wake [--size <cpus>,<memory MiB>,<disk MiB> | --existing] [--guest-files] [--idle-stop]
//                                              (wake it, made at that size if missing, print `woke` if it
//                                               was not running, then its image, exit 0;
//                                               with --guest-files, one this wake started or made gets
//                                               this sidecar's guest files if its own are older)
//   wake and remake take --idle-stop: one they make sleeps after 15 minutes idle (CREATE).
//   Any of these that starts a Sprite it did not make gives it the current
//   relay key first, if its relay refuses this one (renewKey).
//   node sprites-bridge.mjs <sprite> state     (print its state, then its image, without waking it)
//   node sprites-bridge.mjs <sprite> destroy   (delete it and its disk; gone already is fine)
//   node sprites-bridge.mjs <sprite> remake [--size <cpus>,<memory MiB>,<disk MiB>]
//                                              (delete it and its disk, then make it again at that size, else with its memory)
//   node sprites-bridge.mjs <sprite> screen    (a pipe to its screen's websockify)
//   node sprites-bridge.mjs <sprite> command   (a pipe to a command connector's process)
//   node sprites-bridge.mjs <sprite> desk      (one desktop action in, its answer out)
//   node sprites-bridge.mjs <sprite> browser   (one screen script's entry in, its output out;
//                                               exit 3: the Sprite's relay predates it;
//                                               desk --existing too; exit 5 for both:
//                                               the relay refused the Sprite's key)
//   desk and browser exit 4 when the Sprite they woke has no screen's browser in time,
//   or its readiness could not be checked. With --woken, they wait so for one a
//   wake just woke (printed `woke`), as for one they woke themselves.
//   wake, screen, desk and browser accept --existing to wake and connect by name, never create.
//
// pi-env's Connection starts this as it would `ssh host pi-env serve ...` and
// talks the daemon's protocol over our stdin and stdout. The Sprite is a
// microVM on a Sprites platform (SPRITES_URL). Its image (Dockerfile.agent) runs
// agent/sprite-relay.mjs, which starts the daemon for a TCP connection that
// opens with the right secret. We do the platform's "resume": look the
// Sprite up, create it if missing, start it if stopped, wait until its
// entrypoint runs, then connect to its private address and copy bytes.
// With SPRITES_RELAY=connect, a sidecar that can't reach the platform's
// private network connects through the platform instead
// (GET /v2/sprites/{name}/connect, upgraded to raw bytes, unframed).
//
// Direct traffic is not activity to the platform, so while connected we look
// the Sprite up once a minute to keep it from being stopped under us. Once no
// daemon request has been in flight for SPRITES_IDLE_MS we exit; the platform
// stops the Sprite after its own idle time, and the Connection starts us again
// on its next request.
//
// Reads SPRITES_TOKEN, SPRITES_URL and SPRITES_IMAGE from the sidecar's
// environment. The Sprite gets only PORT and the relay secret, which is
// derived from the token, so no new secret is stored anywhere.
import { createHmac, randomBytes } from 'node:crypto';
import { request as httpRequest } from 'node:http';
import { request as httpsRequest } from 'node:https';
import { connect } from 'node:net';
import { guestBatches, VERSION_FILE } from './guest-files.mjs';

const [name, ...given] = process.argv.slice(2);
const idleStop = given.includes('--idle-stop');
const wokenBefore = given.includes('--woken');
const daemonArgs = given.filter(arg => arg !== '--idle-stop' && arg !== '--woken');
const token = process.env.SPRITES_TOKEN;
const image = process.env.SPRITES_IMAGE;
const base = (process.env.SPRITES_URL || '').replace(/\/+$/, '');
const idleMs = Number(process.env.SPRITES_IDLE_MS) || 60000;
const keepAliveMs = Number(process.env.SPRITES_KEEPALIVE_MS) || 60000;
// A first create pulls the agent image, which has taken 144 s; a wake from
// cold storage up to two minutes. Ten minutes covers both.
const bootMs = Number(process.env.SPRITES_BOOT_MS) || 600000;
// A Sprite's relay answers seconds before its screen's browser does, so a
// desktop action or screen script on a Sprite just woken first waits this
// long, at most, for DevTools on the guest's loopback.
const screenWaitMs = Number(process.env.SPRITES_SCREEN_WAIT_MS) || 20000;
const cdpPort = Number(process.env.SPRITES_CDP_PORT) || 9222;
const PORT = 8080;
const throughPlatform = process.env.SPRITES_RELAY === 'connect';
const fail = message => { process.stderr.write(`sprites-bridge: ${message}\n`); process.exit(1); };
const sprite = `${base}/v1/sprites/${encodeURIComponent(name ?? '')}`;
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

// What an agent's Sprite is made with, which cannot be changed later. It is
// never stopped for idleness ('0': sprited's ParseIdle reads it as never), so
// its desktop's browser stays up, and never deleted ('0'); the platform's
// cold storage moves a disk asleep for 14 days and brings it back on wake.
// A self-serve agent's (--idle-stop, Computer#self_serve?) sleeps after 15
// minutes idle instead, freeing its place under the platform's awake cap.
const CREATE = { port: PORT, idle_stop_after: idleStop ? '15m' : '0', idle_destroy_after: '0' };
// Its size when Rails sends none: the install's default, Computer::Size.default.
const DEFAULT_SIZE = { vcpu: 2, mem_mib: 2048, disk_mib: 8192 };

const relaySecret = (spritesToken, spriteName) =>
  createHmac('sha256', spritesToken).update(`agent sprite relay ${spriteName}`).digest('hex');

async function api(path, { method = 'GET', body } = {}) {
  const response = await fetch(`${sprite}${path}`.replace(/\/$/, ''), {
    method, signal: AbortSignal.timeout(bootMs),
    ...(existing ? { redirect: 'manual' } : {}),
    headers: { Authorization: `Bearer ${token}`, ...(body ? { 'Content-Type': 'application/json' } : {}) },
    body: body ? JSON.stringify(body) : undefined
  });
  const text = await response.text();
  let json = {};
  try { json = text ? JSON.parse(text) : {}; } catch {}
  return { status: response.status, ok: response.ok, json };
}

const explain = (what, reply) => `${what} failed (${reply.status}${reply.json.code ? ` ${reply.json.code}` : ''})`;

function checkExisting(row) {
  if (existing && (!row.ok || (Object.hasOwn(row.json ?? {}, 'name') && row.json.name !== name)))
    fail('retained Sprite unavailable');
}

function relayAddress(row) {
  checkExisting(row);
  if (!row.ok || (!row.json.ip && !throughPlatform)) fail(explain('reading the sprite address', row));
  return { ip: row.json.ip, port: Number(row.json.port) || PORT };
}

// A missing Sprite is made at `size` only on the ordinary path. Its `image`
// is the platform's record of what it was made from, which a remake changes
// and SPRITES_IMAGE, what the next one would be made from, does not.
async function ensureRunning(size = DEFAULT_SIZE) {
  let row = await api(''), woke = false, started = false;
  const found = row.status === 404 ? 'missing' : row.json.state;
  checkExisting(row);
  if (row.status === 404) {
    woke = true;
    const made = await fetch(`${base}/v1/sprites`, {
      method: 'POST', signal: AbortSignal.timeout(bootMs),
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ name, image, ...CREATE, ...size, env: { PORT: String(PORT), SPRITE_RELAY_SECRET: relaySecret(token, name) } })
    });
    const reply = { status: made.status, ok: made.ok, json: await made.json().catch(() => ({})) };
    // Another bridge may have created it a moment ago.
    if (!reply.ok && reply.json.code !== 'conflict') fail(explain('creating the sprite', reply));
    started = reply.ok;
    row = await api('');
  }
  if (!row.ok) fail(explain('looking up the sprite', row));
  if (row.json.state !== 'running') woke = true;
  // A disk in cold storage comes back through the same start.
  if (row.json.state === 'stopped' || row.json.state === 'cold') {
    // A Sprite that failed to boot stays stopped until deleted, which would
    // lose the agent's files; that is an operator's call, not ours.
    const restarted = await api('/start', { method: 'POST' });
    if (!restarted.ok) fail(explain('starting the sprite', restarted));
    started = true;
  }
  const deadline = Date.now() + bootMs;
  for (;;) {
    const health = await api('/health');
    if (health.ok && health.json.entrypoint === 'running') break;
    if (Date.now() > deadline) fail('the sprite did not start its relay in time');
    await sleep(1000);
  }
  row = await api('');
  return { ...relayAddress(row), woke, started, found, image: spriteImage(row) };
}

// A Sprite this wake started or made, and so not yet at work, whose guest
// files are older than this sidecar's (agent/guest-files.mjs) gets them,
// then its version file alone, then one restart so its relay, desktop server
// and Chromium load them. Never the platform's ready file. A write that fails
// says so on one line and leaves the Sprite on its old files with no new
// version, so its next start sends the whole set again. Resolves with what the
// restart found, when it restarted the Sprite.
async function refreshGuestFiles(size) {
  try {
    const { version, batches, versionFile } = await guestBatches();
    const have = await api(`/files?path=${encodeURIComponent(VERSION_FILE)}`);
    if (have.ok && Buffer.from(have.json.content_b64 ?? '', 'base64').toString('utf8') === `${version}\n`) return;
    for (const files of [...batches, [versionFile]]) {
      const wrote = await api('/files:batch', { method: 'POST', body: { files } });
      if (!wrote.ok) throw new Error(`${explain('writing them', wrote)}${wrote.json.detail ? `: ${String(wrote.json.detail).replace(/\s+/g, ' ').slice(0, 300)}` : ''}`);
    }
  } catch (error) {
    process.stderr.write(`sprites-bridge: guest files not refreshed on ${name}, which starts on its old files: ${error.message}\n`);
    return;
  }
  // A stop that cannot be asked for is one that failed: the Sprite still runs.
  const stopped = await api('/stop', { method: 'POST' }).catch(error => ({ ok: false, status: error.name, json: {} }));
  if (!stopped.ok) {
    process.stderr.write(`sprites-bridge: guest files written on ${name}, but ${explain('stopping it to load them', stopped)}; they load at its next start\n`);
    return;
  }
  return { ...await ensureRunning(size), woke: true };
}

// The image in the platform's record of the Sprite, when it has one.
const spriteImage = row => typeof row.json.image === 'string' && row.json.image ? row.json.image : undefined;

// A Sprite this process started, not made, whose relay refuses this sidecar's
// key (one made under another platform token) gets the current key in its
// environment file, which its guest reads at each start, then one restart:
// whatever its image, kept or not, since the key is no guest file. That file
// holds only its port and the key, both made here. On a wake with guest
// files, asked after them, so its relay is one that knows AGENT-RELAY. A
// write or stop that fails says so on one line, never with the key, and its
// next start tries again. Resolves with the address to use: the restart's,
// when it restarted it.
const ENVIRONMENT = '/etc/sprite/environment';
async function renewKey(address, size) {
  if (!address.started || address.found === 'missing' || !await keyRefused(address)) return address;
  const content = Buffer.from(`export PORT='${PORT}'\nexport SPRITE_RELAY_SECRET='${relaySecret(token, name)}'\n`);
  const file = { path: ENVIRONMENT, content_b64: content.toString('base64'), mode: 0o600, owner: 'root:root' };
  const wrote = await api('/files:batch', { method: 'POST', body: { files: [file] } }).catch(error => ({ ok: false, status: error.name, json: {} }));
  if (!wrote.ok) {
    process.stderr.write(`sprites-bridge: ${name} refused its relay key, and ${explain('writing the current one', wrote)}\n`);
    return address;
  }
  const stopped = await api('/stop', { method: 'POST' }).catch(error => ({ ok: false, status: error.name, json: {} }));
  if (!stopped.ok) {
    process.stderr.write(`sprites-bridge: relay key written on ${name}, but ${explain('stopping it to load it', stopped)}; it loads at its next start\n`);
    return address;
  }
  return { ...await ensureRunning(size), woke: true };
}
// Running, and on the current key if this started it.
const running = async size => renewKey(await ensureRunning(size), size);

// Whether the screen's browser answers DevTools, waited for once, within
// screenWaitMs, by a probe the agent's own spawner runs on the guest. Any
// answer will do: cdp.mjs gives one without its token 404, an older image's
// Chromium its version; refused means not up yet. A relay that hangs up
// without a byte predates AGENT-COMMAND, so the call itself says the computer is
// too old; a socket that times out is not checked, never up. A probe that could not run (no node, say) knows nothing of the browser
// and is never taken for one that answered.
const PROBE = 'const [port, ms] = process.argv.slice(1).map(Number); setTimeout(() => process.exit(4), ms);' +
  'const ask = () => fetch(`http://127.0.0.1:${port}/json/version`).then(() => process.exit(0), () => setTimeout(ask, 250)); ask();';
async function screenUp(address) {
  const socket = await open(address);
  socket.write(`AGENT-COMMAND ${relaySecret(token, name)}\n${JSON.stringify({ command: 'node', args: ['-e', PROBE, String(cdpPort), String(screenWaitMs)] })}\n`);
  let answer = '', heard = false, timedOut = false, failed = false;
  socket.setTimeout(screenWaitMs + 10000, () => { timedOut = true; socket.destroy(); });
  socket.on('data', chunk => { heard = true; answer = (answer + chunk).slice(-4096); });
  // A reset is how a relay that reads only its hello hangs up on the rest.
  socket.on('error', error => { if (!['ECONNRESET', 'EPIPE'].includes(error.code)) failed = true; });
  await new Promise(resolve => socket.on('close', resolve));
  // Only a relay that hung up without a byte is an old one; a timeout, another
  // error or an answer without an exit says nothing of the browser.
  if (!heard && !timedOut && !failed) return 'up';
  const code = answer.match(/"method":"agent\/exit","params":\{"code":(\w+)/)?.[1];
  return timedOut || failed ? 'not checked' : code === '0' ? 'up' : code === '4' ? 'not started' : 'not checked';
}

// What a desktop action or screen script on the Sprite needs first: its
// relay, and on a Sprite just woken or restarted, by this bridge or by the
// wake before it (--woken), its screen's browser too (exit 4).
async function screenReady() {
  const address = await running();
  const state = address.woke || wokenBefore ? await screenUp(address) : 'up';
  if (state === 'not started') {
    process.stderr.write(`The screen's browser did not start within ${Math.round(screenWaitMs / 1000)} s.\n`);
    process.exit(4);
  }
  if (state === 'not checked') {
    process.stderr.write('The screen\'s browser could not be checked (the readiness probe did not run), so nothing was done.\n');
    process.exit(4);
  }
  return address;
}

// Whether the Sprite's relay refused its key, asked once a screen's hello was
// hung up on, as a relay too old for it does. Every relay since AGENT-RELAY
// came (7 Nov 2026) starts the computer's daemon for it with the right key,
// and its first line comes back; to a wrong key it hangs up without a byte.
// One older still is called refused too, and needs remaking either way.
// The daemon started here stops as the socket closes. A relay that cannot be reached, or holds
// the socket open, did not refuse the key.
async function keyRefused(address) {
  const socket = await open(address).catch(() => null);
  if (!socket) return false;
  socket.write(`AGENT-RELAY ${relaySecret(token, name)} ${randomBytes(16).toString('hex')}\n`);
  // A wrong key is closed after its whole line, so cleanly: a reset is a
  // connection that failed, never a refusal.
  let heard = false, held = false, broken = false;
  socket.setTimeout(15000, () => { held = true; socket.destroy(); });
  socket.on('data', () => { heard = true; socket.destroy(); });
  socket.on('error', () => { broken = true; });
  await new Promise(resolve => socket.on('close', resolve));
  return !heard && !held && !broken;
}
// Exits 5 when it did, else as `otherwise` says.
const hungUpOn = (address, otherwise) => keyRefused(address).then(refused => process.exit(refused ? 5 : otherwise));

// A socket to the Sprite's relay: at its private address, or through the
// platform's connect, which upgrades as a websocket would (so a proxy in
// front passes it) and then carries raw bytes.
function dial({ ip, port }) {
  if (!throughPlatform) return new Promise((resolve, reject) => {
    const socket = connect({ host: ip, port }, () => { socket.off('error', reject); resolve(socket); });
    socket.once('error', reject);
  });
  return new Promise((resolve, reject) => {
    const url = `${base}/v2/sprites/${encodeURIComponent(name)}/connect`;
    const request = (url.startsWith('https:') ? httpsRequest : httpRequest)(url, { headers: {
      Authorization: `Bearer ${token}`, Connection: 'Upgrade', Upgrade: 'websocket',
      'Sec-WebSocket-Version': '13', 'Sec-WebSocket-Key': randomBytes(16).toString('base64') } });
    const timer = setTimeout(() => request.destroy(new Error('connecting through the platform timed out')), bootMs);
    request.on('upgrade', (response, socket, head) => {
      clearTimeout(timer);
      if (head.length) socket.unshift(head);
      resolve(socket);
    });
    request.on('response', response => {
      clearTimeout(timer);
      response.resume();
      reject(new Error(`connecting through the platform failed (${response.statusCode})`));
    });
    request.on('error', error => { clearTimeout(timer); reject(error); });
    request.end();
  });
}

// The relay may still be binding its port just after the entrypoint starts.
async function open({ ip, port }) {
  const deadline = Date.now() + 30000;
  for (;;) {
    try {
      return await dial({ ip, port });
    } catch (error) {
      if (Date.now() > deadline) throw error;
      await sleep(500);
      if (existing) ({ ip, port } = relayAddress(await api('')));
    }
  }
}

// Daemon frames: u32 length, u8 type, u32 request id, ... (pi-env
// docs/protocol.md). Requests (1) start work, results (2) and errors (3) end
// it; pings (6) are not activity. Before the daemon's sync line, stdout is
// not framed, so we only start reading frames after it.
function activity(onIdle) {
  const inFlight = new Set();
  let timer;
  const arm = () => { clearTimeout(timer); if (inFlight.size === 0) timer = setTimeout(onIdle, idleMs); };
  const reader = () => {
    let buffer = Buffer.alloc(0);
    return (chunk, each) => {
      buffer = Buffer.concat([buffer, chunk]);
      while (buffer.length >= 9) {
        const length = buffer.readUInt32BE(0);
        if (buffer.length < 4 + length) break;
        each(buffer[4], buffer.readUInt32BE(5));
        buffer = buffer.subarray(4 + length);
      }
    };
  };
  const fromClient = reader(), fromDaemon = reader();
  let synced = false, pending = Buffer.alloc(0);
  arm();
  return {
    client(chunk) {
      fromClient(chunk, (type, id) => { if (type === 1) { inFlight.add(id); arm(); } });
    },
    daemon(chunk) {
      if (!synced) {
        pending = Buffer.concat([pending, chunk]);
        const end = pending.indexOf('\n', pending.indexOf('PI-ENV '));
        if (pending.indexOf('PI-ENV ') < 0 || end < 0) return;
        synced = true;
        chunk = pending.subarray(end + 1);
      }
      fromDaemon(chunk, (type, id) => { if (type === 2 || type === 3) { inFlight.delete(id); arm(); } });
    }
  };
}

const daemonToken = daemonArgs[0] === 'serve' && daemonArgs[1] === '--token' ? daemonArgs[2] : undefined;
// `wake` and `remake` may say the size to make it at, as "<cpus>,<memory MiB>,<disk MiB>".
const refreshing = daemonArgs[0] === 'wake' && daemonArgs.at(-1) === '--guest-files';
const args = refreshing ? daemonArgs.slice(0, -1) : daemonArgs;
const sized = mode => args[0] === mode &&
  (args.length === 1 || (args.length === 3 && args[1] === '--size' && /^[1-9][0-9]{0,8}(,[1-9][0-9]{0,8}){2}$/.test(args[2])));
const [vcpu, mem_mib, disk_mib] = args.length === 3 ? args[2].split(',').map(Number) : [];
const size = vcpu ? { vcpu, mem_mib, disk_mib } : undefined;
const [mode, option] = args;
const existing = args.length === 2 && option === '--existing' && ['wake', 'screen', 'desk', 'browser'].includes(mode);
const waking = sized('wake') || (existing && mode === 'wake');
const looking = daemonArgs.length === 1 && daemonArgs[0] === 'state';
const destroying = daemonArgs.length === 1 && daemonArgs[0] === 'destroy';
const remaking = sized('remake');
const view = kind => mode === kind && (args.length === 1 || existing);
const screen = view('screen');
const command = daemonArgs.length === 1 && mode === 'command';
const desk = view('desk');
const browser = view('browser');
if (!token) fail('SPRITES_TOKEN is not set');
if (!base) fail('SPRITES_URL is not set');
if (!image) fail('SPRITES_IMAGE is not set');
if (!name || !/^[a-z0-9][a-z0-9-]{0,62}$/.test(name) || (daemonArgs.includes('--existing') && !existing) || (idleStop && !(sized('wake') || remaking)) ||
    (wokenBefore && !(desk || browser)) ||
    !(waking || looking || destroying || remaking || screen || command || desk || browser || /^[0-9a-f]{16,128}$/.test(daemonToken ?? '')))
  fail('usage: sprites-bridge.mjs <sprite> serve --token <hex> | wake [--size c,m,d | --existing] [--guest-files] [--idle-stop] | state | destroy | remake [--size c,m,d] [--idle-stop] | command | screen [--existing] | {desk,browser} [--existing] [--woken]');
if (waking) {
  const woken = await ensureRunning(size);
  const refreshed = refreshing && woken.started ? await refreshGuestFiles(size) : undefined;
  const renewed = await renewKey({ ...(refreshed ?? woken), started: woken.started, found: woken.found }, size);
  // Woken, but started by someone else or from a state this does not start:
  // said, so a Sprite that wakes on its old files is never silent.
  if (refreshing && woken.woke && !woken.started)
    process.stderr.write(`sprites-bridge: guest files not checked on ${name}: it was ${woken.found ?? 'unknown'}, and this wake did not start it\n`);
  // `woke` first when it was not running, or was restarted for its files or
  // key: its screen's browser may not be up yet, which the next desktop action
  // or screen script waits for (computers.mjs, --woken).
  if (woken.woke || renewed.woke) process.stdout.write('woke\n');
  // Its image, for Rails (computers.mjs, wakeSprite), as the platform's record
  // reads once the Sprite is up for good: after any restart for its files or key.
  const made = renewed.image;
  if (made) process.stdout.write(`${made}\n`);
  process.exit(0);
}
// Its agent was deleted. The platform keeps a Sprite made with
// idle_destroy_after '0' forever, so this is the only way it goes.
if (destroying) {
  const gone = await api('', { method: 'DELETE' });
  if (!gone.ok && gone.status !== 404) fail(explain('deleting the sprite', gone));
  process.exit(0);
}
// An operator rebuilds it with the agent's computer held, at the agent's
// size when given it (docs/agent.md). Without one, its memory may have been
// raised by hand on the host, which a create would otherwise put back.
if (remaking) {
  const old = await api('');
  if (!old.ok && old.status !== 404) fail(explain('looking up the sprite', old));
  const memory = Number.isInteger(old.json.mem_mib) && old.json.mem_mib > 0 ? old.json.mem_mib : DEFAULT_SIZE.mem_mib;
  const gone = await api('', { method: 'DELETE' });
  if (!gone.ok && gone.status !== 404) fail(explain('deleting the sprite', gone));
  await ensureRunning(size ?? { ...DEFAULT_SIZE, mem_mib: memory });
  // Said aloud: a platform that reports no size gets the default, which the
  // operator may need to raise again.
  console.log(size ? `remade with ${size.vcpu} CPUs, ${size.mem_mib} MiB of memory and ${size.disk_mib} MiB of disk, as asked` :
    `remade with ${memory} MiB${memory === old.json.mem_mib ? '' : ' (the default: the platform reported no size)'}`);
  process.exit(0);
}
// `cold`: its disk is in cold storage, and a wake takes up to a minute.
// Then its image, on a line of its own, when the platform has one.
if (looking) {
  const row = await api('');
  if (!row.ok && row.status !== 404) fail(explain('looking up the sprite', row));
  const recorded = row.status === 404 ? undefined : spriteImage(row);
  process.stdout.write(`${row.status === 404 ? 'missing' : row.json.state ?? 'unknown'}\n${recorded ? `${recorded}\n` : ''}`);
  process.exit(0);
}
// The screen, a command connector's process (its entry is the first line
// we pass on) or a desktop action (its line; the relay answers and closes):
// bytes both ways until either side closes, and the Sprite kept awake all
// the while, however quiet the pipe.
// One of the screen's scripts (#60): the relay answers `AGENT-BROWSER` first,
// and only then is the entry sent, so a relay made before it, which closes
// the connection on reading the hello, closes it cleanly with nothing to
// answer: exit 3, and the caller knows to go the old way. A connection that
// fails is an error, never that. A relay that refused the key hangs up
// either way: exit 5.
if (browser) {
  const address = await screenReady();
  const socket = await open(address);
  const keepAlive = setInterval(() => api('').catch(() => {}), keepAliveMs);
  socket.write(`AGENT-BROWSER ${relaySecret(token, name)}\n`);
  let head = Buffer.alloc(0), acked = false, failed = false;
  const onHead = chunk => {
    head = Buffer.concat([head, chunk]);
    if (head.length < 14) return;
    socket.off('data', onHead);
    if (head.subarray(0, 14).toString('latin1') !== 'AGENT-BROWSER\n') { failed = true; return void socket.destroy(); }
    acked = true;
    if (head.length > 14) process.stdout.write(head.subarray(14));
    socket.pipe(process.stdout);
    process.stdin.pipe(socket, { end: false });
  };
  socket.on('data', onHead);
  socket.on('error', () => { failed = true; });
  socket.on('close', () => { clearInterval(keepAlive); if (acked) process.exit(0); hungUpOn(address, failed ? 1 : 3); });
} else if (screen || command || desk) {
  const address = await (desk ? screenReady() : running());
  const socket = await open(address);
  const keepAlive = setInterval(() => api('').catch(() => {}), keepAliveMs);
  socket.write(`${screen ? 'AGENT-SCREEN' : command ? 'AGENT-COMMAND' : 'AGENT-DESK'} ${relaySecret(token, name)}\n`);
  let answered = false;
  if (desk && existing) socket.once('data', () => { answered = true; });
  socket.pipe(process.stdout);
  process.stdin.pipe(socket, { end: false });
  // A retained desktop's relay that hangs up without an answer, reset or not
  // (the action line arrives unread), predates AGENT-DESK: exit 3; or it
  // refused the key: exit 5.
  const tooOld = () => desk && existing && !answered;
  let asked;
  const hungUp = () => { clearInterval(keepAlive); asked ??= hungUpOn(address, 3); };
  socket.on('error', error => tooOld() && ['ECONNRESET', 'EPIPE'].includes(error.code) ? hungUp() : process.exit(1));
  socket.on('close', () => {
    clearInterval(keepAlive);
    if (tooOld()) return void hungUp();
    if (!desk) process.exit(0);
    // The relay can close before a slow reader has drained the desktop reply.
    process.stdin.unpipe(socket);
    process.stdin.pause();
    process.exitCode = 0;
  });
  // A desktop action's answer comes after its line; the relay closes.
  if (!desk) process.stdin.on('end', () => { clearInterval(keepAlive); socket.destroy(); });
} else try {
  const socket = await open(await running());
  const keepAlive = setInterval(() => api('').catch(() => {}), keepAliveMs);
  const watch = activity(() => { clearInterval(keepAlive); socket.destroy(); process.exit(0); });
  socket.write(`AGENT-RELAY ${relaySecret(token, name)} ${daemonToken}\n`);
  socket.on('data', chunk => { watch.daemon(chunk); process.stdout.write(chunk); });
  process.stdin.on('data', chunk => { watch.client(chunk); socket.write(chunk); });
  process.stdin.on('end', () => socket.end());
  socket.on('error', error => fail(`the connection to the sprite failed: ${error.message}`));
  socket.on('close', () => { clearInterval(keepAlive); process.exit(0); });
} catch (error) {
  fail(error.message);
}
