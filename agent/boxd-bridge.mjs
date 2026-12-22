// The computer bridge for boxd machines, answering what sprites-bridge.mjs
// answers for the modes browser use needs (test/computer-bridge-conformance.test.mjs):
//
//   node boxd-bridge.mjs <machine> serve --token <hex>   (a pipe to the pi-env daemon, run in the machine)
//   node boxd-bridge.mjs <machine> wake [--size <cpus>,<memory MiB>,<disk MiB> | --existing] [--guest-files] [--idle-stop]
//                                       (wake it, made if missing; `woke` if it was not running, then its image)
//   node boxd-bridge.mjs <machine> state    (its state, then its image, without waking it)
//   node boxd-bridge.mjs <machine> destroy  (delete it and its disk; gone already is fine)
//   node boxd-bridge.mjs <machine> browser [--existing] [--woken]
//                                       (one screen script's entry in, its output out, ending with the
//                                        spawner's exit line; exit 4 when the browser is not there in time)
//   node boxd-bridge.mjs <machine> screen [--existing]
//                                       (a pipe to its screen's websockify, 127.0.0.1:6080 in the machine)
//   node boxd-bridge.mjs <machine> desk [--existing] [--woken]
//                                       (one desktop action in, its answer out, as sprite-relay.mjs's
//                                        AGENT-DESK: posted to 127.0.0.1:8090 with /run/desk/token's
//                                        bearer, which never leaves the machine; exit 4 as browser)
//
// --guest-files has nothing to do: the image carries them, and --idle-stop
// neither: every machine sleeps after 15 idle minutes. Every machine's own web
// route needs a boxd sign-in. Every other
// sprites-bridge mode is not offered on boxd yet, and says so (exit 1).
// boxd has no relay to dial: browser, screen and desk pipe over the SDK's
// streaming exec, to the machine's script-only spawner (agent/guest/spawner.mjs),
// its websockify and its desktop server; no route or port is opened.
//
// Reads SPRITES_IMAGE (the image Rails records, whatever the platform) and
// BOXD_API_KEY, for @boxd-sh/sdk. The key turns nothing on: Rails offers boxd
// only where PI_DURABLE__COMPUTERS lists it.
import { Boxd, NotFoundError } from '@boxd-sh/sdk';

const [name, ...given] = process.argv.slice(2);
const image = process.env.SPRITES_IMAGE;
const SCREEN_WAIT_MS = 20_000;
// A machine that has never booted (bootTimeMs null) is pulling its image, which
// has taken 4 to 6 minutes; one that has, the SDK's own 90 s. Both are under computers.mjs's.
const FIRST_START_MS = 480_000;
const WARM_MS = 90_000;
// --cdp-port <n> and --spawn-socket <path>: DevTools' port and the screen's
// spawner's socket in the machine; --screen-port, --desk-port and --desk-token:
// websockify's port, the desktop server's and its bearer's file
// (agent/guest/entrypoint.sh). Only the tests pass them (a stand-in machine
// has none at the image's place); production passes none.
const tuning = { '--cdp-port': '9222', '--spawn-socket': '/run/browser-spawn/browser.sock',
  '--screen-port': '6080', '--desk-port': '8090', '--desk-token': '/run/desk/token'};
const PORTS = ['--cdp-port', '--screen-port', '--desk-port'];
const tuned = {};
const rest = [];
for (let index = 0; index < given.length; index++) {
  if (!Object.hasOwn(tuning, given[index])) { rest.push(given[index]); continue; }
  const [flag, value] = [given[index], given[index + 1]];
  const valid = PORTS.includes(flag) ? /^[1-9][0-9]{0,4}$/.test(value ?? '') && Number(value) <= 65535 : /^\/[A-Za-z0-9_./-]{1,100}$/.test(value ?? '');
  if (Object.hasOwn(tuned, flag)) { process.stderr.write(`boxd-bridge: ${flag} is given twice\n`); process.exit(1); }
  if (!valid) {
    process.stderr.write(`boxd-bridge: ${flag} needs ${PORTS.includes(flag) ? 'a port' : 'an absolute path'}\n`); process.exit(1);
  }
  tuned[flag] = value;
  index++;
}
const mode = rest.shift();
const CDP_PORT = Number(tuned['--cdp-port'] ?? tuning['--cdp-port']);
const SPAWN_SOCKET = tuned['--spawn-socket'] ?? tuning['--spawn-socket'];
const SCREEN_PORT = Number(tuned['--screen-port'] ?? tuning['--screen-port']);
const DESK_PORT = Number(tuned['--desk-port'] ?? tuning['--desk-port']);
const DESK_TOKEN = tuned['--desk-token'] ?? tuning['--desk-token'];
// Every failure is said here, so here the key is taken out of it, whatever the SDK or boxd put in its message.
const key = process.env.BOXD_API_KEY;
const fail = message => {
  process.stderr.write(`boxd-bridge: ${key ? String(message).replaceAll(key, '[the boxd key]') : message}\n`);
  process.exit(1);
};
const USAGE = 'usage: boxd-bridge.mjs <machine> serve --token <hex> | wake [--size c,m,d | --existing] [--guest-files] [--idle-stop] | state | destroy | screen [--existing] | {desk,browser} [--existing] [--woken]';
const NOT_YET = ['command', 'remake', 'rebase', 'image-pulled', 'stop', 'start'];

const flags = rest.filter(arg => ['--existing', '--guest-files', '--idle-stop'].includes(arg));
const sized = rest.length - flags.length === 2 && rest[0] === '--size' && /^[1-9][0-9]{0,8}(,[1-9][0-9]{0,8}){2}$/.test(rest[1]);
if (!name || !/^[a-z0-9][a-z0-9-]{0,62}$/.test(name)) fail(USAGE);
if (NOT_YET.includes(mode)) fail(`${mode} is not offered on boxd yet`);
if (mode === 'serve' && !(rest.length === 2 && rest[0] === '--token' && /^[0-9a-f]{16,128}$/.test(rest[1]))) fail(USAGE);
if (['state', 'destroy'].includes(mode) && rest.length) fail(USAGE);
if (mode === 'wake' && !(rest.length === flags.length || sized)) fail(USAGE);
if (['browser', 'desk'].includes(mode) && rest.some(arg => !['--existing', '--woken'].includes(arg))) fail(USAGE);
if (mode === 'screen' && rest.some(arg => arg !== '--existing')) fail(USAGE);
if (!['serve', 'wake', 'state', 'destroy', 'browser', 'screen', 'desk'].includes(mode)) fail(USAGE);
if (!image && ['wake', 'browser', 'screen', 'desk'].includes(mode)) fail('SPRITES_IMAGE is not set');
if (!key) fail('BOXD_API_KEY is not set');

// boxd's sizes, as vCPUs and MiB. The vCPUs alone name a size, so only they are sent.
const SIZES = [[1, 4096], [2, 8192], [4, 16384], [8, 32768]];
const [cpus, memory, disk] = sized ? rest[1].split(',').map(Number) : [];
const vcpu = sized && SIZES.find(([v, m]) => v >= cpus && m >= memory)?.[0];
if (sized && !vcpu) fail(`no boxd size has ${cpus} CPUs and ${memory} MiB of memory`);
// Unsized is boxd's smallest, never the org default (its quota).
// Every machine sleeps after 15 idle minutes, one made here and one already
// there alike, so none runs up a bill unwatched.
const IDLE_SUSPEND_SECONDS = 900;
const config = {
  ...(sized ? { vcpu, disk: `${Math.ceil(disk / 1024)}G` } : { vcpu: SIZES[0][0] }),
  autoSuspendTimeout: IDLE_SUSPEND_SECONDS,
  // Only connections opened TO the machine reset its idle clock, never its own
  // outbound traffic, such as its screen's browser (@boxd-sh/sdk machines.d.ts, setIdleIgnoreOutbound).
  idleIgnoreOutbound: true
};

// In the machine: the spawner's socket, tried until it answers or the wait is
// up (exit 4). stdin is not ended into it: the spawner would close early.
const PIPE = 'const net = require("net"); const path = process.argv[2];' +
  'const end = Date.now() + Number(process.argv[1]);' +
  'const dial = () => { const socket = net.connect(path); let open = false;' +
  'socket.on("connect", () => { open = true; socket.write("AGENT-COMMAND\\n"); process.stdin.pipe(socket, { end: false }); socket.pipe(process.stdout); });' +
  'socket.on("error", () => { if (open) process.exit(1); if (Date.now() > end) process.exit(4); setTimeout(dial, 250); });' +
  'socket.on("close", () => { if (open) process.stdout.write("", () => process.exit(0)); }); }; dial();';
// Any DevTools answer within the wait; refused means not up yet.
const PROBE = 'const [port, ms] = process.argv.slice(1).map(Number); setTimeout(() => process.exit(4), ms);' +
  'const ask = () => fetch(`http://127.0.0.1:${port}/json/version`).then(() => process.exit(0), () => setTimeout(ask, 250)); ask();';
// In the machine: websockify, both ways; the viewer leaving ends our half.
const SCREEN = 'const net = require("net"); const socket = net.connect(Number(process.argv[1]), "127.0.0.1");' +
  'socket.on("connect", () => { process.stdin.pipe(socket); socket.pipe(process.stdout); });' +
  'socket.on("error", error => { process.stderr.write("the screen is not answering: " + (error.code || error.message) + "\\n"); process.exit(1); });' +
  'socket.on("close", () => process.stdout.write("", () => process.exit(0)));';
// In the machine: one action line, posted to the desktop server with the
// bearer from its file, the answer as it came; as sprite-relay.mjs's desk()
// does, down to its refusal and its 64 KiB line and 60 s bounds.
const DESK = 'const http = require("http"); const fs = require("fs"); const [port, file] = process.argv.slice(1);' +
  'const say = text => process.stdout.write(text, () => process.exit(0));' +
  'const refuse = () => say(JSON.stringify({ ok: false, error: "The screen is not running." }) + "\\n");' +
  'let line = Buffer.alloc(0), sent = false;' +
  'process.stdin.on("end", () => { if (!sent) process.exit(1); });' +
  'process.stdin.on("data", chunk => { if (sent) return; line = Buffer.concat([line, chunk]); const end = line.indexOf(10);' +
  'if (end < 0) { if (line.length > 65536) process.exit(1); return; } sent = true; process.stdin.pause();' +
  'let token; try { token = fs.readFileSync(file, "utf8").trim(); } catch (error) {' +
  'process.stderr.write("the desktop bearer could not be read: " + (error.code || error.message) + "\\n"); return refuse(); }' +
  'if (!token) return refuse();' +
  'const post = http.request({ host: "127.0.0.1", port: Number(port), path: "/action", method: "POST",' +
  'headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" } }, answer => {' +
  'answer.pipe(process.stdout, { end: false }); answer.on("end", () => say("")); answer.on("error", () => process.exit(1)); });' +
  'post.setTimeout(60000, () => post.destroy(new Error("timeout"))); post.on("error", refuse); post.end(line.subarray(0, end)); });';
const late = () => {
  process.stderr.write(`The screen's browser did not start within ${Math.round(SCREEN_WAIT_MS / 1000)} s.\n`);
  process.exit(4);
};

async function pipeThrough(stream) {
  process.stdin.on('data', chunk => stream.write(chunk));
  process.stdin.on('end', () => stream.end());
  let said = '';
  // Read to its end before the exit is taken, so a last line said just before it is kept.
  const heard = (async () => { for await (const chunk of stream.stderr) said = (said + Buffer.from(chunk).toString('utf8')).slice(-2000); })();
  for await (const chunk of stream.stdout) process.stdout.write(chunk);
  const code = await stream.wait();
  await heard;
  return { code, said: said.trim().split('\n').pop() };
}

try {
  // Only the key, so the one credential in use is the one taken out of failures (never BOXD_TOKEN).
  const boxd = new Boxd({ apiKey: key });
  const look = () => boxd.machines.get(name).catch(error => { if (error instanceof NotFoundError) return null; throw error; });

  // Running, made if missing unless `existing`; `woke` when it was not.
  async function awake(existing) {
    let machine = await look();
    if (!machine && existing) fail(`${name} does not exist`);
    // Neither ends: refused here, by name, rather than left to the SDK's wait.
    if (['failed', 'destroyed'].includes(machine?.status)) fail(`${name} is ${machine.status}`);
    const woke = machine?.status !== 'running';
    const first = machine?.bootTimeMs == null, made = !machine;
    // No env: boxd keeps none, and without a relay secret the
    // image's entrypoint starts no relay, which nothing here dials.
    if (!machine) await boxd.machines.create({ name, image, config });
    else if (machine.status === 'suspended') await boxd.machines.resume(name);
    else if (machine.status === 'hibernated') await boxd.machines.wake(name);
    else if (machine.status === 'stopped') await boxd.machines.start(name);
    if (woke) machine = await ready(first ? FIRST_START_MS : WARM_MS, first, made);
    // Once it is ready. One made here has its idle timer from
    // create; one an earlier turn made, perhaps before every machine slept when
    // idle, gets it now. Either failing is said, and the machine kept.
    if (!made) {
      await boxd.machines.setAutoSuspendTimeout(name, IDLE_SUSPEND_SECONDS);
      await boxd.machines.setIdleIgnoreOutbound(name, true);
    }
    await signedIn();
    return { machine, woke };
  }

  // Its own web route, <machine>.<zone>, behind a boxd sign-in: boxd's org
  // default left it open to anyone.
  // create can't set it (the SDK's proxies are named routes only).
  async function signedIn() {
    const route = await boxd.machines.proxies.setAuth(name, 'on');
    if (!route.auth) fail(`boxd machine ${name}'s web route is still public after asking for a boxd sign-in`);
  }

  // On a machine just woken (here, or by a wake before: --woken), the screen's
  // browser first, within its wait (exit 4), so nothing is done before it.
  async function browserUp({ woke }) {
    if (!woke && !rest.includes('--woken')) return;
    const { exitCode } = await boxd.machines.exec(name, { command: ['node', '-e', PROBE, String(CDP_PORT), String(SCREEN_WAIT_MS)] });
    if (exitCode === 4) late();
    if (exitCode !== 0) {
      process.stderr.write('The screen\'s browser could not be checked (the readiness probe did not run), so nothing was done.\n');
      process.exit(4);
    }
  }

  // One wait, one bound; a miss says what boxd has the machine as then. Only
  // a machine this call made is deleted on a miss, so it never runs on unused;
  // one an earlier turn made is left as it is. A failed delete is said after
  // the miss, not instead.
  async function ready(timeout, first, made) {
    try {
      return await boxd.machines.waitUntilReady(name, { timeout });
    } catch (error) {
      const seen = await look().catch(() => null);
      const missed = `boxd machine ${seen?.id ?? name} was still ${seen?.status ?? 'not readable'} when its ${timeout / 1000} s wait ended ` +
        `(${first ? 'its first start' : 'it has booted before'}): ${error.message}`;
      if (!made) fail(missed);
      const deleted = await boxd.machines.delete(name).then(() => 'so it is deleted', gone => `but deleting it failed: ${gone.message}`);
      fail(`${missed}; it was made for this call, ${deleted}`);
    }
  }

  if (mode === 'state') {
    const machine = await look();
    process.stdout.write(machine ? `${machine.status}\n${machine.imageRef ? `${machine.imageRef}\n` : ''}` : 'missing\n');
  } else if (mode === 'destroy') {
    if (await look()) await boxd.machines.delete(name);
  } else if (mode === 'wake') {
    const { machine, woke } = await awake(rest.includes('--existing'));
    process.stdout.write(`${woke ? 'woke\n' : ''}${machine.imageRef ? `${machine.imageRef}\n` : ''}`);
  } else if (mode === 'screen') {
    await awake(rest.includes('--existing'));
    const { code, said } = await pipeThrough(boxd.machines.streamExec(name, { command: ['node', '-e', SCREEN, String(SCREEN_PORT)] }));
    if (code !== 0) fail(`the pipe to the screen exited ${code}${said ? `: ${said}` : ''}`);
  } else if (mode === 'desk') {
    await browserUp(await awake(rest.includes('--existing')));
    const { code, said } = await pipeThrough(boxd.machines.streamExec(name, { command: ['node', '-e', DESK, String(DESK_PORT), DESK_TOKEN] }));
    if (code !== 0) fail(`the desktop action exited ${code}${said ? `: ${said}` : ''}`);
    // Its answer stands; why the screen refused, if it said, goes to stderr.
    if (said) process.stderr.write(`boxd-bridge: ${key ? said.replaceAll(key, '[the boxd key]') : said}\n`);
  } else if (mode === 'browser') {
    await browserUp(await awake(rest.includes('--existing')));
    const { code, said } = await pipeThrough(boxd.machines.streamExec(name, { command: ['node', '-e', PIPE, String(SCREEN_WAIT_MS), SPAWN_SOCKET] }));
    if (code === 4) late();
    if (code !== 0) fail(`the pipe to the screen's spawner exited ${code}${said ? `: ${said}` : ''}`);
  } else {
    // boxd counts the stream, and pi-env's pings down it, as a connection to the machine, so
    // while it is open the machine never sleeps. The sidecar stops this bridge once no request
    // has been in flight for its idle time (computers.mjs bridgeTransport), which closes it.
    const stream = boxd.machines.streamExec(name, { command: ['pi-env', 'serve', '--token', rest[1]] });
    process.once('SIGTERM', () => { stream.close(); process.exit(0); });
    process.exitCode = (await pipeThrough(stream)).code;
  }
  await boxd.close?.();
  process.exit(process.exitCode ?? 0);
} catch (error) {
  fail(error.message);
}
