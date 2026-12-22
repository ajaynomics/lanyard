// A conversation's computer: where its file and shell tools run. Rails' Computer
// record says whether an agent's conversations have one and which kind
// (it arrives in the agent's definition); this sidecar says which kinds it can
// offer at all.
//
// - `local`: a directory on this machine, only in the trusted single-tenant
//   execution mode (not isolation; see EXECUTION_MODES in runtime.mjs).
// - `sprites`: a microVM on a Sprites platform, reached through the
//   pi-env daemon its image runs (agent/sprites-bridge.mjs,
//   agent/sprite-relay.mjs). Offered only with a token and an image.
// - `ssh`: a folder on a real machine, as one Unix user, over SSH
//   (agent/ssh-computers.mjs). Offered with a folder for its key and hosts.
//
// What each must do is in docs/computers.md.
//
// One computer per conversation: the agent's computer is a template, and each
// conversation gets its own, made the first time it is used. A branch is a new
// conversation, so it starts with a fresh, empty computer.
import { join, dirname, posix } from 'node:path';
import { spawn as spawnProcess } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { mkdir, mkdtemp } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { NodeExecutionEnv } from '@earendil-works/pi-durable/env/node';
import { ok as envOk, err as envErr } from '@earendil-works/pi-durable/env';
import { Connection, RemoteError, RemoteExecutionEnv } from '@earendil-works/pi-env';
import { validAgentSsh, validSsh, validSshScreen } from './ssh-computers.mjs';
import { SPRITE_BOOT_MS } from './sprite-boot.mjs';
import { formatError } from './error-code.mjs';
import { activity } from './daemon-activity.mjs';

export const SPRITE_NAME = /^[a-z0-9][a-z0-9-]{0,62}$/;
// A microVM of the agent's own, on either platform; both are described, and reached, the same way.
export const MICROVMS = Object.freeze(['sprites', 'boxd']);
// A Sprites service a Sprite computer may name (Rails' Computer#sprite_service):
// its platform is SPRITES_<NAME>_URL and its token SPRITES_<NAME>_TOKEN, which
// deploy supplies as it does SPRITES_URL and SPRITES_TOKEN, the unnamed one's.
export const SERVICE_NAME = /^[a-z][a-z0-9]{0,31}$/;
const serviceKeys = service => [`SPRITES_${service.toUpperCase()}_URL`, `SPRITES_${service.toUpperCase()}_TOKEN`];
// Checks a named service is configured: one that is not fails, never falling back to the unnamed one.
export function spritesService(service) {
  if (typeof service !== 'string' || !SERVICE_NAME.test(service)) throw new Error('sprite_service_invalid');
  if (!serviceKeys(service).every(key => process.env[key])) throw new Error(`sprite_service_unconfigured: ${service}`);
  return service;
}

// Which platform makes a microVM is its agent's (Rails' Computer#provider):
// agent/<platform>-bridge.mjs is the command-line bridge every wake, state,
// destroy, screen and browser call below runs for it (sprites-bridge.mjs
// shows what one answers). Unnamed, sprites. A name with no bridge stops the
// sidecar at start, saying which.
export function computerBridge(platform) {
  const name = platform || 'sprites';
  const bridge = join(dirname(fileURLToPath(import.meta.url)), `${name}-bridge.mjs`);
  if (!/^[a-z0-9]+(-[a-z0-9]+)*$/.test(name) || !existsSync(bridge)) throw new Error(`computer_adapter_unknown: ${name}`);
  return bridge;
}

// null (no computer), { provider: 'local' }, { provider: 'sprites' or 'boxd', name, size? } or
// { provider: 'ssh', host, user, folder, keyring, port? }, each with `notesFile`, a boolean: whether the agent's notes file is read,
// and `held: true` while an operator rebuilds it (Computer#hold!): nothing may wake or make it then.
// A Sprite's may say `keepImage: true`, an operator's mark (Computer#keep_image):
// its guest files are left as its image made them (agent/guest-files.mjs).
// A self-serve agent's says `idleStop: true` (Computer#self_serve?): one made
// for it sleeps when idle (sprites-bridge.mjs, CREATE).
// A Sprite's `name` is the agent's prefix; each conversation's Sprite is
// spriteName(prefix, id). Its `size` is what a new one is made with
// (Computer::Size), sent only when it is not the install's default, which
// the bridge makes otherwise. Anything else is not a computer description.
export function validComputer(value) {
  if (value === null || value === undefined) return null;
  if (!value || typeof value !== 'object' || Array.isArray(value)) return undefined;
  const { notesFile, held, keepImage, idleStop, service, ...rest } = value;
  if (service !== undefined && (rest.provider !== 'sprites' || typeof service !== 'string' || !SERVICE_NAME.test(service))) return undefined;
  if (notesFile !== undefined && typeof notesFile !== 'boolean') return undefined;
  if (held !== undefined && held !== true) return undefined;
  if (keepImage !== undefined && (keepImage !== true || !MICROVMS.includes(rest.provider))) return undefined;
  if (idleStop !== undefined && (idleStop !== true || !MICROVMS.includes(rest.provider))) return undefined;
  const notes = { ...(notesFile === undefined ? {} : { notesFile }), ...(held ? { held } : {}), ...(keepImage ? { keepImage } : {}),
    ...(idleStop ? { idleStop } : {}), ...(service === undefined ? {} : { service }) };
  const keys = Object.keys(rest).sort().join(',');
  if (rest.provider === 'local' && keys === 'provider') return { provider: 'local', ...notes };
  if (MICROVMS.includes(rest.provider) && keys === 'name,provider' && typeof rest.name === 'string' && SPRITE_NAME.test(rest.name))
    return { provider: rest.provider, name: rest.name, ...notes };
  if (MICROVMS.includes(rest.provider) && keys === 'name,provider,size' && typeof rest.name === 'string' && SPRITE_NAME.test(rest.name) && validSize(rest.size))
    return { provider: rest.provider, name: rest.name, size: { ...rest.size }, ...notes };
  if (rest.provider === 'ssh' && validSsh(rest)) {
    const { port, ...ssh } = rest;
    const sshKeys = Object.keys(ssh).sort().join(',');
    const target = { provider: 'ssh', host: ssh.host, user: ssh.user, folder: ssh.folder, keyring: ssh.keyring,
      ...(port === undefined ? {} : { port }), ...notes };
    if (sshKeys === 'folder,host,keyring,provider,user') return target;
    if (sshKeys === 'folder,host,keyring,provider,sshScreen,user' && validAgentSsh(rest) && validSshScreen(ssh.sshScreen))
      return { ...target, sshScreen: { ...ssh.sshScreen } };
    // Either kind of SSH keeps the conversation's Sprite for its screen by default.
    if (sshKeys === 'folder,host,keyring,provider,retainedBrowser,user' && ssh.retainedBrowser === true && !held)
      return { ...target, retainedBrowser: true };
    if (sshKeys === 'folder,host,keyring,provider,sandboxBrowser,user' && ssh.sandboxBrowser === true && !held)
      return { ...target, sandboxBrowser: true };
    // An agent's own SSH computer whose browser is behind a relay it names (browser-relay.mjs).
    if (sshKeys === 'browserRelay,folder,host,keyring,provider,user' && ssh.browserRelay === true && validAgentSsh(rest) && !held)
      return { ...target, browserRelay: true };
  }
  return undefined;
}

// Whole CPUs and MiB of memory and of disk; Rails holds them within the
// install's maximum, and this only that they are sizes at all.
const PART = /^[1-9][0-9]{0,8}$/;
const validSize = size => !!size && typeof size === 'object' && !Array.isArray(size) &&
  Object.keys(size).sort().join(',') === 'cpus,diskMib,memoryMib' && Object.values(size).every(part => Number.isInteger(part) && PART.test(String(part)));

// A size as the bridge and the screen's query take it, "4,8192,16384", and back; undefined when it is not one.
export const sizeArgument = ({ cpus, memoryMib, diskMib }) => `${cpus},${memoryMib},${diskMib}`;
export function parseSize(text) {
  const parts = typeof text === 'string' ? text.split(',') : [];
  if (parts.length !== 3 || !parts.every(part => PART.test(part))) return undefined;
  const [cpus, memoryMib, diskMib] = parts.map(Number);
  return { cpus, memoryMib, diskMib };
}

// The conversation's own Sprite: the agent's prefix and the conversation's durable id.
export const spriteName = (prefix, conversationId) => {
  const name = `${prefix}-c${conversationId}`;
  if (!SPRITE_NAME.test(name)) throw new Error('invalid_sprite_name');
  return name;
};

// The conversation's notes file: AGENTS.md in its computer's home folder, which the
// owner may drop there and the agent may keep. Each conversation has its own. Read
// whole or not at all: a file over the limit is reported by size only.
export const NOTES_FILE = 'AGENTS.md';
export const NOTES_LIMIT = 32 * 1024;
// The agent works in its home folder (localEnv and spritesComputers below),
// so the file is in the env's cwd, read through the env: on a Sprite, the
// Sprite reads it. A symbolic link is not followed. null when there is no file.
export async function readNotes(env, context) {
  const opened = await env.openBinaryReader(posix.join(env.cwd, NOTES_FILE), { noFollow: true }, context);
  if (!opened.ok) { if (opened.error.code === 'not_found') return null; throw opened.error; }
  const reader = opened.value;
  try {
    const info = await reader.info(context);
    if (!info.ok) throw info.error;
    const bytes = info.value.size;
    if (bytes > NOTES_LIMIT) return { bytes, text: null };
    const read = await reader.read(0, bytes, context);
    if (!read.ok) throw read.error;
    return { bytes, text: new TextDecoder().decode(read.value) };
  } finally { await reader.close(context); }
}

// The boxd key offers boxd machines to the agents Rails sends as boxd; Rails
// sends one only where PI_DURABLE__COMPUTERS lists boxd.
export const boxdSettings = env => env.BOXD_API_KEY ? { token: env.BOXD_API_KEY, image: env.SPRITES_IMAGE } : undefined;

export function offeredComputers({ execution, sprites, boxd, ssh }) {
  const given = value => typeof value === 'string' && value.length > 0;
  return Object.freeze({ local: execution === 'trusted-local-single-tenant', sprites: given(sprites?.token) && given(sprites?.image),
    boxd: given(boxd?.token) && given(boxd?.image), ssh: given(ssh?.dir) });
}

// The conversation's directory on this machine, <agent folder>/<conversation id>,
// under the agent's root that Rails returned at admission. The shell sees a
// minimal environment, never the sidecar's own (tokens, provider keys).
export async function localEnv({ root, conversationId, shellNetwork, shellTmpDir, isolate }) {
  const cwd = join(root, String(conversationId));
  await mkdir(cwd, { recursive: true, mode: 0o700 });
  if (shellTmpDir) await mkdir(shellTmpDir, { recursive: true, mode: 0o700 });
  const shellEnv = { PATH: '/usr/bin:/bin', LANG: 'C.UTF-8', HOME: cwd, TMPDIR: shellTmpDir ?? '/tmp' };
  const env = new NodeExecutionEnv({ cwd, shellPath: '/bin/bash', shellEnv });
  const exec = env.exec.bind(env);
  // shellEnv overlays process.env unless a call passes inheritEnv: false.
  const wrap = command => shellNetwork !== 'isolated' ? command : isolate(command);
  env.exec = (command, options, ctx) => exec(wrap(command), { ...options, inheritEnv: false, env: shellEnv }, ctx);
  // Spilled tool output (the full text behind a truncated result) goes to
  // shellTmpDir when one is configured, rather than the host temp directory.
  if (shellTmpDir) env.createTempDir = async (prefix, ctx) => {
    if (ctx?.abortSignal?.aborted) return envErr(new Error('aborted'));
    try {
      await mkdir(shellTmpDir, { recursive: true, mode: 0o700 });
      return envOk(await mkdtemp(join(shellTmpDir, prefix ?? 'tmp-')));
    } catch (error) { return envErr(error); }
  };
  return env;
}

// Wakes the Sprite (looks it up, creates or starts it, waits for its
// entrypoint) in a bridge of its own before the daemon connection starts:
// pi-env gives a starting daemon 60 seconds, and a wake may take minutes, up
// to the boot limit (sprite-boot.mjs); one stuck past it fails as
// `wake_timed_out`. At the
// platform's awake cap (429 scope_capacity_exceeded) it fails as
// `computers_busy`; nothing is queued and no other agent is put to sleep.
// A missing Sprite is made at `size`, or the install's default without one;
// one that exists keeps the size it was made with. Resolves with the image
// the platform's record says the Sprite was made from, when it says one.
// With `guestFiles`, one this wake starts or makes gets this sidecar's guest
// files first if its own are older (agent/guest-files.mjs); what the bridge
// says of them goes to `onLog`, else this process's stderr, as a wake that
// works says nothing else. Wakes of one Sprite take turns, so a second never
// finds it mid-restart for its files. With `existing`, a Sprite kept beside an
// SSH computer, it is woken by name and never made: a missing one fails.
//
// That restart would cut any bridge open to the Sprite, so a screen, command,
// desktop action or screen script starts only once the wakes in flight are
// done. A desktop action or screen script on the conversation's own Sprite
// wakes it first too (`wake`, from its env), since it may be what starts it;
// a wake that finds one under way leaves the files to the Sprite's next start;
// an open screen or command keeps its Sprite running, which a wake never restarts.
const wakes = new Map(), actions = new Map();
// Past the boot limit, what a wake's bridge may still wait on: its relay's
// connection (30 s) and its answer to the key (15 s).
const WAKE_GRACE_MS = 60000;
const afterWakes = (name, start) => wakes.has(name) ? wakes.get(name).catch(() => {}).then(start) : start();
function acting(name, child) {
  actions.set(name, (actions.get(name) ?? 0) + 1);
  child.once('close', () => { const left = actions.get(name) - 1; if (left) actions.set(name, left); else actions.delete(name); });
  return child;
}
// Sprites a wake woke or restarted (its bridge printed `woke`), whose screen's
// browser may not be up yet. The next desktop action or screen script waits
// for it, as for one its own bridge woke (--woken), until one gets through.
// `waitForBrowser` waits so on any Sprite, for a caller whose screen's browser did not answer.
const woken = new Set();
// Each machine's bridge, by its name, which its platform's set
// (spritesComputers) records as it reaches it; names are each agent's, so one
// is only ever on one platform. Unrecorded, a Sprite.
const SPRITES_BRIDGE = computerBridge('sprites');
const bridges = new Map();
const bridgeOf = name => bridges.get(name) ?? SPRITES_BRIDGE;
// Each Sprite's named service, which its bridges are told; unrecorded, the unnamed one.
const services = new Map();
const serviceOf = name => services.has(name) ? ['--service', services.get(name)] : [];
// The tests' shorter timings and stand-in DevTools port for every Sprites
// bridge started here (sprites-bridge.mjs --boot-ms, --keepalive-ms,
// --screen-wait-ms, --cdp-port); production sets none. Returns what puts the
// last ones back, for a test's t.after.
let tuning = {};
const TUNING_FLAGS = { bootMs: '--boot-ms', keepAliveMs: '--keepalive-ms', screenWaitMs: '--screen-wait-ms', cdpPort: '--cdp-port' };
export function tuneSpritesBridges(settings = {}) {
  const before = tuning;
  const next = {};
  for (const [key, value] of Object.entries(settings)) {
    if (!Object.hasOwn(TUNING_FLAGS, key) || !(Number.isInteger(Number(value)) && Number(value) > 0)) throw new Error(`tuneSpritesBridges: ${key} ${value}`);
    next[key] = Number(value);
  }
  tuning = next;
  return () => { tuning = before; };
}
const tuned = bridge => bridge !== SPRITES_BRIDGE ? [] :
  Object.entries(tuning).flatMap(([key, value]) => [TUNING_FLAGS[key], String(value)]);
// Every bridge started here is told its Sprite's named service, when it has one.
const spawn = (program, [bridge, name, ...rest], options) => spawnProcess(program, [bridge, name, ...serviceOf(name), ...rest, ...tuned(bridge)], options);
function screenBridge(name, mode, existing, timeout, waitForBrowser = false) {
  const wait = waitForBrowser || woken.has(name);
  const child = acting(name, spawn(process.execPath, [bridgeOf(name), name, mode, ...(existing ? ['--existing'] : []), ...(wait ? ['--woken'] : [])],
    { stdio: ['pipe', 'pipe', 'pipe'], timeout }));
  child.once('close', code => { if (code === 0) woken.delete(name); });
  return child;
}
export function wakeSprite(name, size, { guestFiles = false, existing = false, idleStop = false, onLog, graceMs = WAKE_GRACE_MS } = {}) {
  if (!SPRITE_NAME.test(name)) return Promise.reject(new Error('invalid_sprite_name'));
  const wake = (wakes.get(name) ?? Promise.resolve()).catch(() => {}).then(() => new Promise((resolve, reject) => {
    const refresh = guestFiles && !actions.has(name);
    const how = existing ? ['--existing'] : [...(size ? ['--size', sizeArgument(size)] : []), ...(idleStop ? ['--idle-stop'] : [])];
    const child = spawn(process.execPath, [bridgeOf(name), name, 'wake', ...how, ...(refresh ? ['--guest-files'] : [])],
      { stdio: ['ignore', 'pipe', 'pipe'] });
    // Said with what the bridge says, so a skipped refresh is never silent.
    let stderr = guestFiles && !refresh ? `sprites-bridge: guest files not checked on ${name}: a desktop action or screen script is under way\n` : '';
    let stdout = '';
    child.stdout.setEncoding('utf8').on('data', text => { stdout = (stdout + text).slice(-1024); });
    child.stderr.setEncoding('utf8').on('data', text => { stderr = (stderr + text).slice(-2000); });
    // A bridge that outlives its boot limit and its relay's checks is stuck:
    // stopped, said, and its wake fails, so the next one takes its turn.
    let late = false;
    const timer = setTimeout(() => { late = true; child.kill('SIGKILL'); }, (bridgeOf(name) === SPRITES_BRIDGE && tuning.bootMs ? tuning.bootMs : SPRITE_BOOT_MS) + graceMs);
    child.on('error', reject);
    child.on('close', (code, signal) => {
      clearTimeout(timer);
      if (late) {
        (onLog ?? (text => process.stderr.write(text)))(`sprites-bridge wake ${name} stopped: still running after its boot limit and ${graceMs / 1000} s:\n${stderr}`);
        return reject(new Error('wake_timed_out'));
      }
      if (code === 0) {
        if (stderr) (onLog ?? (text => process.stderr.write(text)))(stderr);
        const [first, ...rest] = stdout.trim().split('\n');
        if (first === 'woke') woken.add(name);
        return resolve((first === 'woke' ? rest[0] : first) || undefined);
      }
      if (/scope_capacity_exceeded/.test(stderr)) return reject(new Error('computers_busy'));
      reject(new Error(whyExited('wake', name, stderr, code, signal, onLog)));
    });
  }));
  wakes.set(name, wake);
  wake.catch(() => {}).finally(() => { if (wakes.get(name) === wake) wakes.delete(name); });
  return wake;
}

// The Sprite's state as the platform says it ("running", "stopped", "cold",
// "missing") and the image its record says it was made from (null when none),
// looked up without waking it; rejects when it cannot be read. "cold" is a disk
// in cold storage, which a wake takes up to a minute to bring back.
export function spriteState(name, { onLog, execPath = process.execPath } = {}) {
  if (!SPRITE_NAME.test(name)) return Promise.reject(new Error('invalid_sprite_name'));
  return new Promise((resolve, reject) => {
    const child = spawn(execPath, [bridgeOf(name), name, 'state'], { stdio: ['ignore', 'pipe', 'pipe'], timeout: 5000 });
    let out = '';
    let stderr = '';
    child.stdout.setEncoding('utf8').on('data', text => { out = (out + text).slice(-1024); });
    child.stderr.setEncoding('utf8').on('data', text => { stderr = (stderr + text).slice(-2000); });
    child.on('error', error => {
      (onLog ?? (text => process.stderr.write(text)))(`sprites-bridge state ${name} failed to start: ${formatError(error)}\n`);
      reject(Object.assign(new Error('sprite_state_failed'), { code: 'sprite_unavailable' }));
    });
    child.on('close', (code, signal) => {
      if (code !== 0) {
        const reason = whyExited('state', name, stderr, code, signal, onLog);
        return reject(Object.assign(new Error(reason === 'sprite_unavailable' ? 'sprite_state_failed' : reason), { code: 'sprite_unavailable' }));
      }
      const [state, image, lastActiveAt] = out.replace(/\n+$/, '').split('\n');
      resolve({ state: state || null, image: image || null, lastActiveAt: lastActiveAt || null });
    });
  });
}

// A bridge says why on its last line. One that crashed ends in Node's footer, and one a signal
// ended may say nothing: what it wrote and how it exited go to the log, not to the person (#1056).
function whyExited(what, name, stderr, code, signal, onLog) {
  const last = stderr.trim().split('\n').pop();
  if (last && !signal && !NODE_FOOTER.test(last)) return last;
  (onLog ?? (text => process.stderr.write(text)))(`sprites-bridge ${what} ${name} exited (code ${code ?? 'none'}, signal ${signal ?? 'none'}):\n${stderr}`);
  return 'sprite_unavailable';
}

function runBridgeAction(what, name, bridgeArgs, { env, timeoutMs = 30000, onLog } = {}) {
  if (!SPRITE_NAME.test(name)) return Promise.reject(new Error('invalid_sprite_name'));
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [bridgeOf(name), name, ...bridgeArgs], {
      stdio: ['ignore', 'pipe', 'pipe'],
      timeout: timeoutMs,
      ...(env ? { env } : {}),
    });
    let stdout = '';
    let stderr = '';
    child.stdout.setEncoding('utf8').on('data', text => { stdout = (stdout + text).slice(-1024); });
    child.stderr.setEncoding('utf8').on('data', text => { stderr = (stderr + text).slice(-2000); });
    child.on('error', reject);
    child.on('close', (code, signal) => {
      if (code === 0) return resolve(stdout);
      const error = new Error(whyExited(what, name, stderr, code, signal, onLog));
      if (code === 6) error.code = 'image_not_pulled';
      reject(error);
    });
  });
}

// Deletes the Sprite and its disk, for a deleted agent; one already gone is fine.
export const destroySprite = (name, { onLog } = {}) => runBridgeAction('destroy', name, ['destroy'], { timeoutMs: 30000, onLog });
export const checkImagePulled = (name, { image, onLog } = {}) => runBridgeAction('image-pulled', name, ['image-pulled'], {
  env: image ? { ...process.env, SPRITES_IMAGE: image } : undefined,
  timeoutMs: 30000,
  onLog,
});
export const stopSprite = (name, { onLog } = {}) => runBridgeAction('stop', name, ['stop'], { timeoutMs: 120000, onLog });
export const startSprite = (name, { onLog } = {}) => runBridgeAction('start', name, ['start'], { timeoutMs: 120000, onLog });
export async function rebaseSprite(name, { image, onLog } = {}) {
  const env = image ? { ...process.env, SPRITES_IMAGE: image } : undefined;
  const out = await runBridgeAction('rebase', name, ['rebase'], { env, timeoutMs: 300000, onLog });
  const match = out.trim().match(/^rebased onto (.+?)(?: \(([^)]+)\))?, its files kept$/);
  return match?.[1] || image || null;
}

// `wake`, from the env of the conversation's own Sprite (spritesComputers), wakes
// it as its connection does: the bridge below would otherwise start a stopped one
// itself, without its guest files. A failed wake is left to the bridge, which
// fails the same way and says so in the action's own words.
const abortedError = signal => signal?.reason instanceof Error ? signal.reason : new Error('aborted');
const waitWithAbort = (promise, signal) => {
  if (!signal) return promise;
  if (signal.aborted) return Promise.reject(abortedError(signal));
  return new Promise((resolve, reject) => {
    const onAbort = () => reject(abortedError(signal));
    signal.addEventListener('abort', onAbort, { once: true });
    promise.then(
      value => { signal.removeEventListener('abort', onAbort); resolve(value); },
      error => { signal.removeEventListener('abort', onAbort); reject(error); }
    );
  });
};
const wokenFirst = (name, wake, start, { signal, logError = line => console.error(line) } = {}) => {
  if (signal?.aborted) return Promise.reject(abortedError(signal));
  const pending = wake
    ? wake().catch(error => logError(`sidecar: ERROR: computer ${name} wake before action failed: ${formatError(error)}`, { category: 'sprite_wake_failed' })).then(() => wakes.get(name)?.catch(() => {}))
    : wakes.get(name)?.catch(() => {});
  return pending ? waitWithAbort(pending, signal).then(start) : start();
};

// One desktop action on the Sprite's screen (desktop.mjs): its JSON line to
// the relay's AGENT-DESK, which posts it to the desktop control server with a
// bearer the agent never sees. Resolves with the answer as it came, '' when
// the relay closed without one (a Sprite made before AGENT-DESK), or null when
// the bridge failed or ran out of time. Only the ordinary desktop tries the old way.
// Rejects, saying so, when the Sprite it woke has no screen's browser in time
// (the bridge's exit 4), so no frame from before the browser is taken.
// With `existing`, a relay that closed without an answer is too old (exit 3).
// A relay that refused the Sprite's key is never called too old (exit 5).
export function deskAction(name, action, { timeoutMs = 90000, maxBytes = 16 * 1024 * 1024, existing = false, wake, logError } = {}, context) {
  if (!SPRITE_NAME.test(name)) return Promise.reject(new Error('invalid_sprite_name'));
  const signal = context?.abortSignal;
  return wokenFirst(name, wake, () => new Promise((resolve, reject) => {
    if (signal?.aborted) return reject(abortedError(signal));
    const child = screenBridge(name, 'desk', existing, timeoutMs);
    const onAbort = () => child.kill('SIGKILL');
    signal?.addEventListener('abort', onAbort, { once: true });
    const done = () => signal?.removeEventListener('abort', onAbort);
    const parts = [];
    let bytes = 0;
    const said = lastLine(child);
    child.stdout.on('data', part => { bytes += part.length; if (bytes <= maxBytes) parts.push(part); else child.kill(); });
    child.stdin.on('error', () => {});
    child.on('error', () => { done(); signal?.aborted ? reject(abortedError(signal)) : resolve(null); });
    child.on('close', code => {
      done();
      if (signal?.aborted) return reject(abortedError(signal));
      return code === 5 ? reject(new Error(KEY_REFUSED)) : code === 4 ? reject(new Error(said())) :
        code === 3 && existing ? reject(new Error(SCREEN_TOO_OLD)) :
        resolve(code === 0 && bytes <= maxBytes ? Buffer.concat(parts).toString('utf8') : null);
    });
    child.stdin.write(`${JSON.stringify(action)}\n`);
  }), { signal, logError });
}

// One of the screen's scripts (visit.mjs, fill.mjs, pay.mjs, answer.mjs, upload.mjs) on
// the Sprite, as `browser`, through the relay's AGENT-BROWSER (#60): the only
// user that can reach the screen's DevTools. Called as env.exec is, with the
// same answer, its output given to onOutput once it ends; or null when the
// Sprite's relay predates AGENT-BROWSER (the bridge's exit 3), where the
// caller goes the old way, through the agent's own exec. A sign-in or card in
// `env` goes from here to the script, through no process of the agent's.
const EXIT_LINE = '{"jsonrpc":"2.0","method":"agent/exit"';
// With `existing`, as a retained browser's desktop (desktop.mjs), it never makes the Sprite,
// and has no old way: a relay that predates AGENT-BROWSER or AGENT-DESK (the bridge's
// exit 3) has an image older than its screen tools, which an operator updates;
// making it again would lose what its browser keeps.
// The screen's own reasons (`screen_too_old`, and `screen_not_ready` for a
// Sprite woken without its screen's browser in time) are worded for the agent.
export const SCREEN_TOO_OLD = 'This computer\'s image is older than its screen tools, so nothing was done. ' +
  'Ask an operator to update it.';
// The bridge's exit 5: the Sprite's relay refused the key the platform's token
// gives it (one made under another token), whatever its image.
export const KEY_REFUSED = 'This computer refused its relay key, so nothing was done. Ask an operator to renew its key.';
// With `waitForBrowser`, it runs only once the screen's browser answers, as on a Sprite just woken.
export function screenScript(name, argv, { timeout = 45, env = {}, onOutput, maxBytes = 32 * 1024 * 1024, existing = false, wake, waitForBrowser = false, logError } = {}, context) {
  if (!SPRITE_NAME.test(name)) return Promise.reject(new Error('invalid_sprite_name'));
  const [command, ...args] = argv;
  const signal = context?.abortSignal;
  const aborted = () => ({ ok: false, error: { code: 'aborted', message: 'aborted' } });
  return wokenFirst(name, wake, () => new Promise(resolve => {
    if (signal?.aborted) return resolve(aborted());
    // A wake may take two minutes before the script's own time starts.
    const child = screenBridge(name, 'browser', existing, (timeout + 150) * 1000, waitForBrowser);
    const onAbort = () => child.kill('SIGKILL');
    signal?.addEventListener('abort', onAbort, { once: true });
    const done = () => signal?.removeEventListener('abort', onAbort);
    const parts = [];
    let bytes = 0;
    const said = lastLine(child);
    const woke = sawWake(child);
    child.stdout.on('data', part => { bytes += part.length; if (bytes <= maxBytes) parts.push(part); else child.kill(); });
    child.stdin.on('error', () => {});
    const failed = (message, why = 'screen_failed') => resolve({ ok: false, error: { code: why, message } });
    child.on('error', error => { done(); signal?.aborted ? resolve(aborted()) : failed(error.message); });
    child.on('close', code => {
      done();
      if (signal?.aborted) return resolve(aborted());
      if (code === 5) return failed(KEY_REFUSED, 'key_refused');
      if (code === 3) return existing ? failed(SCREEN_TOO_OLD, 'screen_too_old') : resolve(null);
      if (code === 4) return failed(said(), 'screen_not_ready');
      const text = Buffer.concat(parts).toString('utf8');
      const at = text.lastIndexOf(EXIT_LINE);
      let exit;
      try { exit = at >= 0 ? JSON.parse(text.slice(at)) : null; } catch {}
      if (code !== 0 || bytes > maxBytes || typeof exit?.params?.code !== 'number') return failed(`The screen's browser did not answer${whyBridge(said())}.`);
      const output = text.slice(0, at).replace(/\n$/, '');
      if (output) onOutput?.(output, context, { stream: 'stdout' });
      if (exit.params.stderr) onOutput?.(exit.params.stderr, context, { stream: 'stderr' });
      resolve({ ok: true, value: { exitCode: exit.params.code, ...(woke() === undefined ? {} : { woke: woke() }) } });
    });
    child.stdin.write(`${JSON.stringify({ command, args, env })}\n`);
  }), { signal, logError }).catch(error => signal?.aborted ? aborted() : Promise.reject(error));
}

// What a bridge said as it failed, for its error. Its lines are its own, but some carry what the platform answered
// (sprites-bridge.mjs explain), so anything long enough to be a token, key or secret is taken out, and it is capped.
const whyBridge = line => {
  const tokens = Object.entries(process.env).filter(([key, value]) => /^SPRITES_(?:[A-Z0-9]+_)?TOKEN$/.test(key) && value).map(([, value]) => value);
  const said = tokens.reduce((text, token) => text.replaceAll(token, '[redacted]'), line).replace(/[A-Za-z0-9+/=_-]{32,}/g, '[redacted]')
    .replace(/\/\/[^/\s@]+@/g, '//[redacted]@').trim();
  return said ? `: ${said.length > 300 ? `${said.slice(0, 300)}…` : said}` : '';
};

// Whether a browser bridge woke its Sprite (true), found it running (false),
// or did not say (undefined): its own line, never a reason it exited.
const WAKE_LINE = /^sprites-bridge: (woke|running)$/;
function sawWake(child) {
  let text = '', woke;
  child.stderr.setEncoding('utf8').on('data', part => {
    if (woke !== undefined) return;
    text = (text + part).slice(-4096);
    const line = text.split('\n').slice(0, -1).map(line => line.trim()).find(line => WAKE_LINE.test(line));
    if (line) woke = line.endsWith('woke');
  });
  return () => woke;
}

// The last line a bridge wrote to stderr, which says why it exited.
function lastLine(child) {
  let text = '';
  child.stderr.setEncoding('utf8').on('data', part => { text = (text + part).slice(-2000); });
  return () => text.trim().split('\n').map(line => line.trim()).filter(line => line && !NODE_FOOTER.test(line) && !WAKE_LINE.test(line)).pop() ?? '';
}

// The version line Node writes last after an uncaught exception.
const NODE_FOOTER = /^Node\.js v\d+\.\d+\.\d+$/;

// How long a daemon connection with nothing in flight stays open.
const IDLE_MS = 60000;

// A bridge's daemon connection, as pi-env's own spawn makes one, ended here once no request has been
// in flight for `idleMs` (daemon-activity.mjs): the Connection lets it go before the bridge is
// stopped, so the next request starts a new bridge and none goes to one on its way out. The
// bridge deciding left that window open.
function bridgeTransport(idleMs, command) {
  return async (token, events) => {
    const [program, ...args] = await command();
    const child = spawnProcess(program, [...args, 'serve', '--token', token], { stdio: ['pipe', 'pipe', 'pipe'] });
    let heard = false;
    const watch = activity(idleMs, () => events.end('pi-env connection idle'));
    child.once('error', error => events.end(new RemoteError({ code: 'spawn_error', message: error.message, lost: true })));
    child.stdout.on('data', chunk => { heard = true; watch.daemon(chunk); events.data(chunk); });
    child.stderr.setEncoding('utf8').on('data', text => events.log(text));
    child.once('exit', () => { if (heard) events.end('pi-env connection lost'); });
    child.once('close', code => events.end(heard ? 'pi-env connection lost' : `pi-env exited with code ${code} before it was ready`));
    child.stdin.on('error', () => {});
    const exited = new Promise(resolve => { child.once('exit', resolve); child.once('error', () => { if (child.pid === undefined) resolve(); }); });
    return {
      write: data => { watch.client(Buffer.from(data.buffer, data.byteOffset, data.byteLength)); child.stdin.write(data); },
      close: () => { watch.stop(); child.stdin.end(); child.kill(); return exited; },
    };
  };
}

// One daemon connection per Sprite, that is per conversation. It ends when the
// daemon has been idle (bridgeTransport), which stops the bridge and so stops
// it keeping the Sprite awake; the connection wakes the Sprite and starts a
// new bridge on its next request. The bridges read SPRITES_TOKEN, SPRITES_URL
// and SPRITES_IMAGE from the environment this process passes on.
// `onImage(name, image)` hears the image the platform has for each Sprite a
// wake made or started, so Rails tracks what it runs (`Conversation#sprite_image`);
// a remade or rebased Sprite says its new one at its next wake.
// `bridge` is its platform's (computerBridge), Sprites unless said.
// `idleMs` shortens a daemon connection's idle minute (bridgeTransport): the tests' alone.
export function spritesComputers({ token, image, onLog, onImage, logError, idleMs, bridge = SPRITES_BRIDGE } = {}) {
  if (!token) throw new Error('sprites_token_required');
  if (!image) throw new Error('sprites_image_required');
  const reach = (name, service) => {
    if (SPRITE_NAME.test(name)) { bridges.set(name, bridge); if (service) services.set(name, service); else services.delete(name); }
    return name;
  };
  const connections = new Map();
  // The size each Sprite was last asked for, whether its image is kept and
  // whether it sleeps when idle, which its connection wakes it with.
  const sizes = new Map();
  // The last onImage failure class reported for each Sprite, so repeated wakes
  // on a broken channel report once until the error changes or clears.
  const imageReportFailures = new Map();
  // Every wake brings a Sprite it starts up to this sidecar's guest files,
  // unless the computer is marked to keep its image.
  const waking = (size, keepImage, idleStop) => [size, { guestFiles: keepImage !== true, idleStop: idleStop === true, onLog }];
  const reportError = logError ?? (line => (onLog ?? (text => process.stderr.write(text)))(`${line}\n`));
  // Never in the wake's way; one that did not reach Rails is told at the next wake.
  const wake = async (name, ...waked) => {
    const made = await wakeSprite(name, ...waked);
    if (!made) return;
    Promise.resolve().then(() => onImage?.(name, made)).then(
      () => { imageReportFailures.delete(name); },
      error => {
        const failure = formatError(error);
        if (imageReportFailures.get(name) === failure) return;
        imageReportFailures.set(name, failure);
        reportError(`sidecar: ERROR: computer ${name} image report failed: ${failure}`, { category: 'sprite_image_report_failed' });
      }
    );
  };
  const connection = (name, size, keepImage, idleStop) => {
    if (!SPRITE_NAME.test(name)) throw new Error('invalid_sprite_name');
    sizes.set(name, waking(size, keepImage, idleStop));
    if (!connections.has(name)) connections.set(name, new Connection({ onLog, transport: bridgeTransport(idleMs ?? IDLE_MS,
      async () => { await wake(name, ...sizes.get(name)); const b = bridgeOf(name); return [process.execPath, b, name, ...serviceOf(name), ...(b === SPRITES_BRIDGE ? ['--awake', ...tuned(b)] : [])]; }) }));
    return connections.get(name);
  };
  // The Sprite an SSH computer keeps beside it is woken first only to bring its
  // guest files, and only when Rails said its image is not kept: an older Rails
  // says nothing, and that Sprite is reached as it is, started by its bridge.
  const wakeKept = (name, keepImage) => keepImage === false ? () => wake(name, undefined, { guestFiles: true, existing: true, onLog }) : undefined;
  const pipe = async (name, mode, size, existing = false, keepImage, idleStop) => {
    if (existing) await wokenFirst(name, wakeKept(name, keepImage), () => {}, { logError: reportError }); else await wake(name, ...waking(size, keepImage, idleStop));
    const child = spawn(process.execPath, [bridgeOf(name), name, mode, ...(existing ? ['--existing'] : [])], { stdio: ['pipe', 'pipe', 'pipe'] });
    child.stderr.setEncoding('utf8').on('data', text => onLog?.(text));
    return child;
  };
  const machines = {
    state: name => spriteState(name, { onLog }),
    // Its connection closes first, so nothing wakes it again as it goes.
    async destroy(name) {
      connections.get(name)?.close();
      connections.delete(name);
      sizes.delete(name);
      imageReportFailures.delete(name);
      await destroySprite(name, { onLog });
    },
    // Stopped with its files kept (Rails' ComputerStopJob): only a running one,
    // and its connection closes first; nothing is made or woken to be stopped.
    async stop(name) {
      const looked = await spriteState(name, { onLog });
      if (!looked) throw Object.assign(new Error('sprite_state_failed'), { code: 'sprite_unavailable' });
      if (looked.state !== 'running') return false;
      connections.get(name)?.close();
      connections.delete(name);
      await stopSprite(name, { onLog });
      return true;
    },
    async rebase(name, { image } = {}) {
      const looked = await spriteState(name, { onLog });
      if (!looked) throw Object.assign(new Error('sprite_state_failed'), { code: 'sprite_unavailable' });
      if (looked.state === 'missing') throw Object.assign(new Error('sprite not found'), { code: 'not_found' });
      if (looked.state !== 'running' && looked.state !== 'stopped')
        throw Object.assign(new Error(`sprite is ${looked.state}`), { code: 'sprite_not_rebaseable' });
      await checkImagePulled(name, { image, onLog });
      if (looked.state === 'running') {
        connections.get(name)?.close();
        connections.delete(name);
        await stopSprite(name, { onLog });
        let rebasedImage;
        try {
          rebasedImage = await rebaseSprite(name, { image, onLog });
        } catch (error) {
          if (!String(error?.message ?? '').includes('will not start until rebased')) {
            await startSprite(name, { onLog }).catch(restartError => {
              onLog?.(`sprites-bridge restart after failed rebase ${name} failed: ${restartError?.message ?? restartError}\n`);
            });
          }
          throw error;
        }
        await startSprite(name, { onLog });
        return { image: rebasedImage, state: 'running' };
      }
      const rebasedImage = await rebaseSprite(name, { image, onLog });
      return { image: rebasedImage, state: 'stopped' };
    },
    // The agent works in the Sprite's home folder.
    async env(name, size, { keepImage = false, idleStop = false, signal } = {}) {
      const link = connection(name, size, keepImage, idleStop);
      const { home } = await link.info(signal);
      const env = new RemoteExecutionEnv({ connection: link, id: `sprites:${name}`, cwd: home, shellEnv: { HOME: home, LANG: 'C.UTF-8' } });
      // The screen's scripts run as `browser`, not through the agent's exec (#60).
      // They and desktop actions may be what starts the Sprite again after it slept,
      // so they wake it first, as its connection does.
      const wakeFirst = () => wake(name, ...waking(size, keepImage, idleStop));
      env.onScreen = (argv, options, context) => screenScript(name, argv, { ...options, wake: wakeFirst, logError: reportError }, context);
      env.onDesk = (action, options, context) => deskAction(name, action, { ...options, wake: wakeFirst, logError: reportError }, context);
      return env;
    },
    // The Sprite an SSH computer keeps beside it for its screen (runtime.mjs),
    // where its desktop acts and its screen's scripts run, reached by name and
    // never made, and woken first as `wakeKept` says.
    retained(name, { keepImage } = {}) {
      const wakeFirst = wakeKept(name, keepImage);
      return { id: `sprites:${name}`,
        onScreen: (argv, options, context) => screenScript(name, argv, { ...options, existing: true, wake: wakeFirst, logError: reportError }, context),
        onDesk: (action, options, context) => deskAction(name, action, { ...options, existing: true, wake: wakeFirst, logError: reportError }, context) };
    },
    // The conversation's screen: wakes the Sprite, then a bridge whose stdin and
    // stdout are a byte pipe to the screen's websockify, keeping the Sprite
    // awake until either end closes. `keepImage` unsaid is false here, but
    // leaves an `existing` one as it is.
    screen: (name, size, { existing = false, keepImage, idleStop } = {}) => pipe(name, 'screen', size, existing, keepImage, idleStop),
    // A command connector's process (command-connectors.mjs): the same pipe,
    // to the command the relay starts from the entry sent as its first line.
    async command(name, spec, size, { keepImage = false, idleStop = false } = {}) {
      const child = await pipe(name, 'command', size, false, keepImage, idleStop);
      child.stdin.write(`${JSON.stringify(spec)}\n`);
      return { stdin: child.stdin, stdout: child.stdout, kill: () => child.kill() };
    },
    close() { for (const link of connections.values()) link.close(); connections.clear(); sizes.clear(); }
  };
  // Every name it is asked about is its platform's, and its service's, from then on (bridgeOf, serviceOf).
  const on = service => Object.fromEntries(Object.entries(machines).map(([key, act]) => [key, key === 'close' ? act : (name, ...rest) => act(reach(name, service), ...rest)]));
  // The same, for Sprites on a named service; one not configured fails here.
  return { ...on(), serving: service => on(spritesService(service)) };
}
