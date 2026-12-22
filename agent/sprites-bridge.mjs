// Carries one pi-env daemon connection to an agent's Sprite (agent/computers.mjs).
//
//   node sprites-bridge.mjs <sprite> [--service <name>] serve --token <hex>
//   Any of these takes --service <name> first: the Sprite is then on that named
//   service, SPRITES_<NAME>_URL with SPRITES_<NAME>_TOKEN (computers.mjs, spritesService).
//   node sprites-bridge.mjs <sprite> serve --token <hex>
//   node sprites-bridge.mjs <sprite> wake [--size <cpus>,<memory MiB>,<disk MiB> | --existing] [--guest-files] [--idle-stop]
//                                              (wake it, made at that size if missing, print `woke` if it
//                                               was not running, then its image, exit 0;
//                                               with --guest-files, it gets this sidecar's guest files
//                                               if its own are older, running or not)
//   wake and remake take --idle-stop: one they make sleeps after 15 minutes idle (CREATE).
//   Any of these that starts a Sprite it did not make gives it the current
//   relay key first, if its relay refuses this one (renewKey); one whose relay
//   takes no connection fails, saying RelayUnreachable (open).
//   node sprites-bridge.mjs <sprite> state     (print its state, then its image, without waking it)
//   node sprites-bridge.mjs <sprite> destroy   (delete it and its disk; gone already is fine)
//   node sprites-bridge.mjs <sprite> remake [--size <cpus>,<memory MiB>,<disk MiB>]
//                                              (delete it and its disk, then make it again at that size, else with its memory)
//   node sprites-bridge.mjs <sprite> rebase    (swap a stopped sprite onto SPRITES_IMAGE, keeping its files)
//   node sprites-bridge.mjs <sprite> image-pulled (exit 0 if SPRITES_IMAGE is cached on the platform, 6 if missing)
//   node sprites-bridge.mjs <sprite> stop      (stop a running sprite without deleting it)
//   node sprites-bridge.mjs <sprite> start     (start a stopped sprite without creating or deleting it)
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
// daemon request has been in flight for a minute we exit, and the Connection
// starts us again on its next request. Exiting stops nothing: only a Sprite
// made with --idle-stop (a self-serve agent's) is stopped by the platform,
// after 15 idle minutes; any other is never stopped for idleness (CREATE, below).
//
// Reads SPRITES_TOKEN, SPRITES_URL and SPRITES_IMAGE from the sidecar's
// environment. The Sprite gets only PORT and the relay secret, which is
// derived from the token, so no new secret is stored anywhere.
import { createHmac, randomBytes } from 'node:crypto';
import { guestBatches, RESTART_FILES, VERSION_FILE } from './guest-files.mjs';
import { SPRITE_BOOT_MS } from './sprite-boot.mjs';
import { open as openRelay } from './relay-dial.mjs';
import { formatError } from './error-code.mjs';

const [name, ...argv] = process.argv.slice(2);
const service = argv[0] === '--service' ? argv[1] : undefined;
const given = service === undefined ? argv : argv.slice(2);
if (argv[0] === '--service' && !/^[a-z][a-z0-9]{0,31}$/.test(service ?? '')) {
  process.stderr.write('sprites-bridge: --service needs a plain lower-case name\n'); process.exit(1);
}
const KEY = service === undefined ? 'SPRITES_' : `SPRITES_${service.toUpperCase()}_`;
const idleStop = given.includes('--idle-stop');
const wokenBefore = given.includes('--woken');
const awake = given.includes('--awake');
// The tests' timings and DevTools' port, as arguments only tuneSpritesBridges
// passes (computers.mjs); production passes none. --boot-ms: the boot limit (sprite-boot.mjs).
// --keepalive-ms: how often an open connection is kept alive. --screen-wait-ms:
// how long a desktop action or screen script on a Sprite just woken waits for
// DevTools, as a Sprite's relay answers seconds before its screen's browser does.
// --cdp-port: DevTools' port on the guest's loopback.
const TUNING = { '--boot-ms': [SPRITE_BOOT_MS, 'milliseconds'],
  '--keepalive-ms': [60000, 'milliseconds'], '--screen-wait-ms': [20000, 'milliseconds'], '--cdp-port': [9222, 'a port'] };
const tuned = {};
const daemonArgs = [];
for (let index = 0; index < given.length; index++) {
  const arg = given[index];
  if (arg === '--idle-stop' || arg === '--woken' || arg === '--awake') continue;
  if (!Object.hasOwn(TUNING, arg)) { daemonArgs.push(arg); continue; }
  const value = Number(given[index + 1]);
  if (Object.hasOwn(tuned, arg)) { process.stderr.write(`sprites-bridge: ${arg} is given twice\n`); process.exit(1); }
  if (!given[index + 1] || !Number.isInteger(value) || value <= 0 || (arg === '--cdp-port' && value > 65535)) {
    const unit = TUNING[arg][1];
    process.stderr.write(`sprites-bridge: ${arg} needs ${unit === 'a port' ? 'a port' : `a whole number of ${unit}`}\n`); process.exit(1);
  }
  tuned[arg] = value;
  index++;
}
const setting = flag => tuned[flag] ?? TUNING[flag][0];
const token = process.env[`${KEY}TOKEN`];
const image = process.env.SPRITES_IMAGE;
const base = (process.env[`${KEY}URL`] || '').replace(/\/+$/, '');
const keepAliveMs = setting('--keepalive-ms');
const bootMs = setting('--boot-ms');
const screenWaitMs = setting('--screen-wait-ms');
const cdpPort = setting('--cdp-port');
const PORT = 8080;
const throughPlatform = process.env.SPRITES_RELAY === 'connect';
const fail = message => { process.stderr.write(`sprites-bridge: ${message}\n`); process.exit(1); };
const finish = (code = 0) => process.stdout.write('', () => process.exit(code));
const reason = error => {
  const detail = error?.cause?.code || error?.cause?.message;
  return detail && !String(error?.message).includes(detail) ? `${error.message} (${detail})` : error?.message ?? String(error);
};
const sprite = `/v1/sprites/${encodeURIComponent(name ?? '')}`;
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

function parseJsonReply(text, what, status, { ok = false, reportNonJson = true } = {}) {
  if (!text) return {};
  try { return JSON.parse(text); } catch (error) {
    // The error whole: V8 puts the start of the reply in SyntaxError.message.
    const line = `invalid JSON from ${what} (HTTP ${status}): ${formatError(error)}`;
    if (ok) throw Object.assign(new Error(line), { name: error?.name ?? 'Error' });
    if (reportNonJson) console.error(`sprites-bridge: ${line}`);
    return {};
  }
}

// Report keep-alive failures once per failure run without dropping the bridge.
function startKeepAlive() {
  let failing = false, inFlight = false;
  return setInterval(async () => {
    if (inFlight) return;
    inFlight = true;
    try {
      const reply = await api('', { reportNonJson: !failing });
      if (reply.ok) {
        if (failing) {
          failing = false;
          console.error('sprites-bridge: keep-alive recovered');
        }
      } else if (!failing) {
        failing = true;
        console.error(`sprites-bridge: keep-alive failed (${reply.status})`);
      }
    } catch (error) {
      if (!failing) {
        failing = true;
        console.error(`sprites-bridge: keep-alive failed (${error?.name || 'Error'})`);
      }
    } finally {
      inFlight = false;
    }
  }, keepAliveMs);
}

async function platformApi(path, { method = 'GET', body, label = path || '/', reportNonJson = true, timeoutMs = bootMs } = {}) {
  const response = await fetch(`${base}${path}`, {
    method, signal: AbortSignal.timeout(timeoutMs),
    ...(existing ? { redirect: 'manual' } : {}),
    headers: { Authorization: `Bearer ${token}`, ...(body ? { 'Content-Type': 'application/json' } : {}) },
    body: body ? JSON.stringify(body) : undefined
  });
  return { status: response.status, ok: response.ok, json: parseJsonReply(await response.text(), `${method} ${label}`, response.status, { ok: response.ok, reportNonJson }) };
}
const api = (path, opts) => platformApi(`${sprite}${path}`, { ...opts, label: path || '/' });

// The platform's errors say `code`, or `error` with a `message`.
const explain = (what, reply) => {
  const { code = reply.json.error, message } = reply.json;
  return `${what} failed (${reply.status}${code ? ` ${code}` : ''})${message ? `: ${message}` : ''}`;
};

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
    const reply = { status: made.status, ok: made.ok, json: parseJsonReply(await made.text(), 'POST /v1/sprites', made.status, { ok: made.ok }) };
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
  // Each check waits only what is left of bootMs, so the whole wait ends near it, not up to twice it.
  const deadline = Date.now() + bootMs;
  for (;;) {
    const left = deadline - Date.now();
    if (left <= 0) fail('the sprite did not start its relay in time');
    const health = await api('/health', { timeoutMs: Math.min(bootMs, Math.max(1, left)) }).catch(error => {
      // Its timeout is no longer than what was left, so a check timed out is out of time, whatever the clock says.
      if (error?.name === 'TimeoutError') fail('the sprite did not start its relay in time');
      throw error;
    });
    if (health.ok && health.json.entrypoint === 'running') break;
    if (Date.now() > deadline) fail('the sprite did not start its relay in time');
    await sleep(1000);
  }
  if (woke || (!row.json.ip && !throughPlatform)) row = await api('');
  return { ...relayAddress(row), woke, started, found, image: spriteImage(row) };
}

// At every wake, running or started here: a Sprite whose guest files are
// older than this sidecar's (agent/guest-files.mjs) gets them, then its
// version file alone. Only if its desktop server, relay or mask changed
// (RESTART_FILES), one restart, so the turn after the wake finds them loaded.
// Never the platform's ready file. A write that fails says so on one line and
// leaves no new version, so the next wake sends the whole set again. Resolves
// with what the restart found, when it restarted the Sprite. One that needs a
// restart first sets its version to PENDING, so a set cut short after a
// restart file was written still restarts at the next wake.
const content = file => Buffer.from(file.json.content_b64 ?? '', 'base64');
const PENDING = 'restart\n';
async function refreshGuestFiles(size) {
  let restart = false;
  try {
    const { version, batches, versionFile } = await guestBatches();
    const have = await api(`/files?path=${encodeURIComponent(VERSION_FILE)}`);
    if (have.ok && content(have).toString('utf8') === `${version}\n`) return;
    const owed = have.ok && content(have).toString('utf8') === PENDING;
    restart = owed;
    const shipped = new Map(batches.flat().map(file => [file.path, Buffer.from(file.content_b64, 'base64')]));
    for (const path of restart ? [] : RESTART_FILES) {
      // A read that fails has no bytes, so it never matches a shipped (non-empty) file: changed.
      restart ||= !content(await api(`/files?path=${encodeURIComponent(path)}`)).equals(shipped.get(path));
    }
    const pending = { ...versionFile, content_b64: Buffer.from(PENDING).toString('base64') };
    for (const files of [...(restart && !owed ? [[pending]] : []), ...batches, [versionFile]]) {
      const wrote = await api('/files:batch', { method: 'POST', body: { files } });
      if (!wrote.ok) throw new Error(`${explain('writing them', wrote)}${wrote.json.detail ? `: ${String(wrote.json.detail).replace(/\s+/g, ' ').slice(0, 300)}` : ''}`);
    }
  } catch (error) {
    process.stderr.write(`sprites-bridge: guest files not refreshed on ${name}, which starts on its old files: ${error.message}\n`);
    return;
  }
  if (!restart) return;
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
  if (!address.started || address.found === 'missing') return address;
  if (!await keyRefused(address).catch(error => fail(`${error.name}: ${error.message}`))) return address;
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
// answer but 503 will do: cdp.mjs gives one without its token 404, an older image's
// Chromium its version; refused, or cdp.mjs's 503 while its Chromium has not
// yet answered on its pipe, means not up yet. A relay that hangs up
// without a byte predates AGENT-COMMAND, so the call itself says the computer is
// too old; a socket that times out is not checked, never up. A probe that could not run (no node, say) knows nothing of the browser
// and is never taken for one that answered.
const PROBE = 'const [port, ms] = process.argv.slice(1).map(Number); setTimeout(() => process.exit(4), ms);' +
  'const attemptMs = Math.min(1000, Math.max(250, ms));' +
  'const ask = () => fetch(`http://127.0.0.1:${port}/json/version`, { signal: AbortSignal.timeout(attemptMs) }).then(response => response.status === 503 ? setTimeout(ask, 250) : process.exit(0), () => setTimeout(ask, 250)); ask();';
async function screenUp(address) {
  const socket = await open(address);
  let answer = '', heard = false, timedOut = false, failed = false;
  // A reset is how a relay that reads only its hello hangs up on the rest.
  const onError = error => { if (!['ECONNRESET', 'EPIPE'].includes(error.code)) failed = true; };
  socket.on('error', onError);
  if (socket.earlyError) onError(socket.earlyError);
  if (!socket.destroyed) {
    socket.setTimeout(screenWaitMs + 10000, () => { timedOut = true; socket.destroy(); });
    socket.on('data', chunk => { heard = true; answer = (answer + chunk).slice(-4096); });
    socket.write(`AGENT-COMMAND ${relaySecret(token, name)}\n${JSON.stringify({ command: 'node', args: ['-e', PROBE, String(cdpPort), String(screenWaitMs)] })}\n`);
    await new Promise(resolve => socket.on('close', resolve));
  }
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
// The daemon started here stops as the socket closes. A relay that holds the
// socket open took the key, as one that refuses hangs up at once, and is
// said. One that cannot be reached is RelayUnreachable (open).
async function keyRefused(address) {
  const socket = await open(address);
  // A wrong key is closed after its whole line, so cleanly: a reset is a
  // connection that failed, never a refusal.
  let heard = false, held = false, broken = Boolean(socket.earlyError);
  socket.on('error', () => { broken = true; });
  if (!socket.destroyed) {
    socket.setTimeout(15000, () => { held = true; socket.destroy(); });
    socket.on('data', () => { heard = true; socket.destroy(); });
    socket.write(`AGENT-RELAY ${relaySecret(token, name)} ${randomBytes(16).toString('hex')}\n`);
    await new Promise(resolve => socket.on('close', resolve));
  }
  if (held) process.stderr.write(`sprites-bridge: ${name}'s relay took its key but sent nothing in 15 s\n`);
  return !heard && !held && !broken;
}
// Exits 5 when it did, else as `otherwise` says, which a relay that cannot be
// reached gets too, said.
const hungUpOn = (address, otherwise) => keyRefused(address)
  .catch(error => { process.stderr.write(`sprites-bridge: ${error.name}: ${error.message}\n`); return false; })
  .then(refused => process.exit(refused ? 5 : otherwise));

// The relay at `address`, through the platform where SPRITES_RELAY=connect
// says so (relay-dial.mjs). Waking by name, its address is looked up again
// before each retry.
const open = address => openRelay(address, { name, platform: throughPlatform ? { base, token } : undefined,
  readdress: existing ? async () => relayAddress(await api('')) : undefined });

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
const rebasing = daemonArgs.length === 1 && daemonArgs[0] === 'rebase';
const checkingImage = daemonArgs.length === 1 && daemonArgs[0] === 'image-pulled';
const stopping = daemonArgs.length === 1 && daemonArgs[0] === 'stop';
const starting = daemonArgs.length === 1 && daemonArgs[0] === 'start';
const view = kind => mode === kind && (args.length === 1 || existing);
const screen = view('screen');
const command = daemonArgs.length === 1 && mode === 'command';
const desk = view('desk');
const browser = view('browser');
if (!token) fail(`${KEY}TOKEN is not set`);
if (!base) fail(`${KEY}URL is not set`);
if (!image) fail('SPRITES_IMAGE is not set');
if (!name || !/^[a-z0-9][a-z0-9-]{0,62}$/.test(name) || (daemonArgs.includes('--existing') && !existing) || (idleStop && !(sized('wake') || remaking)) ||
    (wokenBefore && !(desk || browser)) || (awake && !daemonToken) ||
    !(waking || looking || destroying || remaking || rebasing || checkingImage || stopping || starting || screen || command || desk || browser || /^[0-9a-f]{16,128}$/.test(daemonToken ?? '')))
  fail('usage: sprites-bridge.mjs <sprite> serve --token <hex> | wake [--size c,m,d | --existing] [--guest-files] [--idle-stop] | state | destroy | remake [--size c,m,d] [--idle-stop] | rebase | image-pulled | stop | start | command | screen [--existing] | {desk,browser} [--existing] [--woken]');
try {
  if (waking) {
    const woken = await ensureRunning(size);
    const refreshed = refreshing ? await refreshGuestFiles(size) : undefined;
    const renewed = await renewKey({ ...(refreshed ?? woken), started: woken.started, found: woken.found }, size);
    // `woke` first when it was not running, or was restarted for its files or
    // key: its screen's browser may not be up yet, which the next desktop action
    // or screen script waits for (computers.mjs, --woken).
    if (woken.woke || renewed.woke) process.stdout.write('woke\n');
    // Its image, for Rails (computers.mjs, wakeSprite), as the platform's record
    // reads once the Sprite is up for good: after any restart for its files or key.
    const made = renewed.image;
    if (made) process.stdout.write(`${made}\n`);
    finish(0);
  } else if (destroying) {
    // Its agent was deleted. The platform keeps a Sprite made with
    // idle_destroy_after '0' forever, so this is the only way it goes.
    const gone = await api('', { method: 'DELETE' });
    if (!gone.ok && gone.status !== 404) fail(explain('deleting the sprite', gone));
    finish(0);
  } else if (remaking) {
    // An operator rebuilds it with the agent's computer held, at the agent's
    // size when given it (docs/agent.md). Without one, its memory may have been
    // raised by hand on the host, which a create would otherwise put back.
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
    finish(0);
  } else if (checkingImage) {
    const found = await platformApi(`/v1/images/digest?image=${encodeURIComponent(image)}`);
    if (found.status === 404) {
      process.stderr.write(`sprites-bridge: ${explain('checking the sprite image', found)}\n`);
      process.exit(6);
    }
    if (!found.ok) fail(explain('checking the sprite image', found));
    finish(0);
  } else if (rebasing) {
    const rebased = await api('/rebase', { method: 'POST', body: { image } });
    // A failed rebuild leaves it unable to start until a rebase goes through.
    if (rebased.status === 500) fail(`${explain('rebasing the sprite', rebased)}; it will not start until rebased: run rebase again`);
    if (rebased.status === 409 && (rebased.json.error === 'image_not_pulled' || rebased.json.code === 'image_not_pulled')) {
      process.stderr.write(`sprites-bridge: ${explain('rebasing the sprite', rebased)}\n`);
      process.exit(6);
    }
    if (!rebased.ok) fail(explain('rebasing the sprite', rebased));
    console.log(`rebased onto ${rebased.json.image ?? image}${rebased.json.image_digest ? ` (${rebased.json.image_digest})` : ''}, its files kept`);
    finish(0);
  } else if (stopping) {
    const stopped = await api('/stop', { method: 'POST' });
    if (!stopped.ok) fail(explain('stopping the sprite', stopped));
    finish(0);
  } else if (starting) {
    const started = await api('/start', { method: 'POST' });
    if (!started.ok) fail(explain('starting the sprite', started));
    finish(0);
  } else if (looking) {
    // `cold`: its disk is in cold storage, and a wake takes up to a minute.
    // Then its image, and its last activity timestamp if present, without waking it.
    const row = await api('');
    if (!row.ok && row.status !== 404) fail(explain('looking up the sprite', row));
    const recorded = row.status === 404 ? undefined : spriteImage(row);
    const rawLastActive = row.status === 404 ? undefined : (row.json.last_active_at ?? row.json.lastActiveAt);
    const lastActive = typeof rawLastActive === 'string' && rawLastActive && rawLastActive !== '0001-01-01T00:00:00Z' ? rawLastActive : undefined;
    process.stdout.write(`${row.status === 404 ? 'missing' : row.json.state ?? 'unknown'}\n${recorded ? `${recorded}\n` : lastActive ? '\n' : ''}${lastActive ? `${lastActive}\n` : ''}`);
    finish(0);
  } else if (browser) {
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
    const address = await screenReady();
    // Whether this woke the Sprite (or the wake before it did), so waited for its
    // browser, or found it running: the sidecar says so if the script cannot run.
    process.stderr.write(address.woke || wokenBefore ? 'sprites-bridge: woke\n' : 'sprites-bridge: running\n');
    const socket = await open(address);
    const keepAlive = startKeepAlive();
    let head = Buffer.alloc(0), acked = false, failed = Boolean(socket.earlyError);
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
    socket.on('error', () => { failed = true; });
    socket.on('close', () => {
      clearInterval(keepAlive);
      if (!acked) return void hungUpOn(address, failed ? 1 : 3);
      // The relay can close before a slow reader has drained the script's output and exit line.
      process.stdin.unpipe(socket);
      process.stdin.pause();
      process.stdin.unref?.();
      process.exitCode = failed ? 1 : 0;
    });
    if (socket.destroyed) { clearInterval(keepAlive); hungUpOn(address, failed ? 1 : 3); }
    else { socket.on('data', onHead); socket.write(`AGENT-BROWSER ${relaySecret(token, name)}\n`); }
  } else if (screen || command || desk) {
    const address = await (desk ? screenReady() : running());
    const socket = await open(address);
    const keepAlive = startKeepAlive();
    let answered = false, failed = false;
    // A retained desktop's relay that hangs up without an answer, reset or not
    // (the action line arrives unread), predates AGENT-DESK: exit 3; or it
    // refused the key: exit 5.
    const tooOld = () => desk && existing && !answered;
    let asked;
    const hungUp = () => { clearInterval(keepAlive); asked ??= hungUpOn(address, 3); };
    const onError = error => {
      if (tooOld() && ['ECONNRESET', 'EPIPE'].includes(error.code)) return void hungUp();
      failed = true;
    };
    const onClose = () => {
      clearInterval(keepAlive);
      if (tooOld() && !failed) return void hungUp();
      // The relay can close before a slow reader has drained the reply.
      process.stdin.unpipe(socket);
      process.stdin.pause();
      process.stdin.unref?.();
      process.exitCode = failed ? 1 : 0;
    };
    socket.on('error', onError);
    socket.on('close', onClose);
    if (socket.earlyError) { onError(socket.earlyError); if (socket.destroyed) onClose(); }
    else if (socket.destroyed) onClose();
    else {
      if (desk && existing) socket.once('data', () => { answered = true; });
      socket.write(`${screen ? 'AGENT-SCREEN' : command ? 'AGENT-COMMAND' : 'AGENT-DESK'} ${relaySecret(token, name)}\n`);
      socket.pipe(process.stdout);
      process.stdin.pipe(socket, { end: false });
      // A desktop action's answer comes after its line; the relay closes.
      if (!desk) process.stdin.on('end', () => { clearInterval(keepAlive); socket.destroy(); });
    }
  } else {
    const row = awake && !throughPlatform ? await api('') : null;
    const address = awake && throughPlatform ? { ip: undefined, port: PORT }
      : row?.ok && row.json.state === 'running' && row.json.ip ? relayAddress(row) : await running();
    const socket = await open(address);
    const keepAlive = startKeepAlive();
    socket.on('error', error => fail(`the connection to the sprite failed: ${error.message}`));
    socket.on('close', () => { clearInterval(keepAlive); process.exit(0); });
    if (socket.earlyError) fail(`the connection to the sprite failed: ${socket.earlyError.message}`);
    if (socket.destroyed) { clearInterval(keepAlive); process.exit(0); }
    socket.write(`AGENT-RELAY ${relaySecret(token, name)} ${daemonToken}\n`);
    socket.on('data', chunk => process.stdout.write(chunk));
    process.stdin.on('data', chunk => socket.write(chunk));
    process.stdin.on('end', () => socket.end());
  }
} catch (error) {
  fail(reason(error));
}
