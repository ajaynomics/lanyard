// The screen's Chromium and the one way to drive it (#60). Run as `browser`
// by agent/guest/entrypoint.sh; it starts Chromium with
// --remote-debugging-pipe, so Chromium itself listens on no port, and starts
// it again when it closes.
//
// A debugging port on loopback answers every user on the computer, the
// agent's shell included, and through it any page's fields: a password just
// filled. So DevTools is served here instead, on 127.0.0.1's DevTools port
// (9222), only under a path holding a token made at each boot, which only
// `browser` can read (/run/browser/cdp-token). Anything else gets 404.
// visit.mjs, fill.mjs, pay.mjs and answer.mjs run as `browser`
// (agent/guest/spawner.mjs) with AGENT_CDP set to http://127.0.0.1:9222/<token>,
// and see what they saw on Chromium's own port:
//
//   GET /<token>/json/version, /json/list, /json/close/<id>, /json/activate/<id>, PUT /json/new?<url>
//   POST /<token>/forget: forget.mjs's; see forget() below
//   WebSocket /<token>/devtools/browser and /<token>/devtools/page/<target id>
//
// Chromium's pipe is one connection; each WebSocket here is a client on it. A
// page's socket is a session attached to that page (Target.attachToTarget,
// flattened), its id hidden from the client as Chromium's own page socket
// would; the sessions a client opens (a frame from another site) are its own.
// Each message's id is renumbered on the pipe and given back on the way out.
//
// Unlike Chromium's own /json/list, the list is not ordered by last use: the
// pipe has no such order.
import { createServer } from 'node:http';
import { createHash, timingSafeEqual } from 'node:crypto';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { rmSync } from 'node:fs';
import { connect } from 'node:net';

// It reads what its clients send, and drives the person's browser; never as root.
if (process.getuid?.() === 0) { console.error('cdp: refusing to run as root'); process.exit(1); }
// Its arguments are the tests' alone; agent/guest/entrypoint.sh passes none,
// and no setting in the environment stands in for one.
//   --port <n>          DevTools' port; 0, any free one (said as it listens)
//   --restart-ms, --healthy-ms, --start-ms <ms>   the waits below, shortened
//   --chromium <path>   a stand-in Chromium
//   --no-sandbox        Chromium without its sandbox, for a test run as a user that has none
const VALUED = { '--port': 9222, '--restart-ms': 2000, '--healthy-ms': 60000, '--start-ms': 30000, '--chromium': 'chromium' };
const flags = {};
const argv = process.argv.slice(2);
for (let index = 0; index < argv.length; index++) {
  const flag = argv[index];
  if (flag !== '--no-sandbox' && !Object.hasOwn(VALUED, flag)) { console.error(`cdp: unknown argument ${flag}`); process.exit(1); }
  if (Object.hasOwn(flags, flag)) { console.error(`cdp: ${flag} is given twice`); process.exit(1); }
  if (flag === '--no-sandbox') { flags[flag] = true; continue; }
  const value = argv[++index] ?? '';
  const valid = flag === '--chromium' ? value.startsWith('/') : flag === '--port' ? /^[0-9]{1,5}$/.test(value) && Number(value) <= 65535 : /^[1-9][0-9]*$/.test(value);
  if (!valid) { console.error(`cdp: ${flag} needs ${flag === '--chromium' ? 'an absolute path' : flag === '--port' ? 'a port' : 'a whole number of milliseconds'}`); process.exit(1); }
  flags[flag] = flag === '--chromium' ? value : Number(value);
}
const setting = flag => flags[flag] ?? VALUED[flag];
const token = process.env.SPRITE_CDP_TOKEN ?? '';
const PORT = setting('--port');
// Chromium on a display that isn't there, or one that dies at once, is
// started again after a wait that doubles each time, up to 32 times the
// first; a run that answered DevTools and lasted HEALTHY_MS starts the waits
// over. A run that never answered is a failed start, however long it lasted:
// it resets nothing.
const FIRST_WAIT_MS = setting('--restart-ms');
const LONGEST_WAIT_MS = FIRST_WAIT_MS * 32;
const HEALTHY_MS = setting('--healthy-ms');
if (!/^[0-9a-f]{32,128}$/.test(token)) { console.error('cdp: SPRITE_CDP_TOKEN is not set'); process.exit(1); }
const chromium = setting('--chromium');
const pause = ms => new Promise(resolve => setTimeout(resolve, ms));

// --- Chromium on the pipe: JSON messages, each ending in a NUL byte.
let pipe = null;
// Whether Chromium has answered on the pipe since it last started. It takes
// seconds to, and this holds the port from boot, so until it has, DevTools
// says the browser is not running (503), to anyone: a readiness probe
// (sprites-bridge.mjs screenUp) waits for it, and no call waits on a browser
// that may never answer. It says nothing else to anyone without the token.
let answered = false;
// A Chromium alive but not answering holds the pipe and never exits, so it is
// never started again on its own. Browser.getVersion, the cheapest call there
// is, has a deadline: ANSWER_MS when asked for DevTools (inside visit.mjs's
// own 5 s), START_MS after it starts, which takes seconds on a busy Sprite.
// Missed, DevTools says so (504) and this Chromium is killed, to be started
// again as one that closed is.
//
// A Chromium that misses START_MS SILENT_STARTS times in a row, with no
// answer between, will not answer the next time either: a dialog it shows
// at start (an extension it cannot read, say) holds it silent every time.
// So it is not started again: cdp.mjs says why once, loudly, and stays up,
// holding the port and answering every request with 503 and the reason.
// Exiting would end the entrypoint (agent/guest/entrypoint.sh exits as soon
// as a child does), and the platform would start the whole computer again,
// and this with it: the same loop, one level up.
const ANSWER_MS = 4000;
const START_MS = setting('--start-ms');
const SILENT_STARTS = 3;
const DID_NOT_ANSWER = 'the browser did not answer';
// Why Chromium is no longer started, once it is not.
let gaveUp = null;
let browserProcess = null;
// The current Chromium's exit, for shutdown() to wait on.
let browserExited = null;
// Set on SIGTERM (shutdown): no Chromium starts again, and nothing but its close goes down the pipe.
let stopping = false;
const silent = child => {
  if (stopping || !child || child !== browserProcess || child.exitCode !== null || child.signalCode !== null || child.killed) return;
  console.error('cdp: the browser did not answer; starting it again');
  child.kill('SIGKILL');
};
let next = 0;
const internal = new Map();
const pending = new Map();
const owners = new Map();
const clients = new Set();

function write(message) {
  if (!pipe || (stopping && message.method !== 'Browser.close')) return false;
  pipe.write(`${JSON.stringify(message)}\0`);
  return true;
}
// A call of this process's own, for the HTTP endpoints and a page socket's
// session; within `ms`, when given, or DID_NOT_ANSWER.
function call(method, params = {}, sessionId, ms) {
  return new Promise((resolve, reject) => {
    const id = ++next;
    const timer = ms && setTimeout(() => { internal.delete(id); reject(new Error(DID_NOT_ANSWER)); }, ms);
    internal.set(id, { resolve: value => { clearTimeout(timer); resolve(value); }, reject: error => { clearTimeout(timer); reject(error); } });
    if (!write({ id, method, params, ...(sessionId ? { sessionId } : {}) })) { clearTimeout(timer); internal.delete(id); reject(new Error('the browser is not running')); }
  });
}
// A DevTools call on the current Chromium with a deadline: missed, that
// Chromium is killed so browse() starts it again.
function ask(method, params = {}, ms = ANSWER_MS) {
  const asked = browserProcess;
  return call(method, params, undefined, ms)
    .catch(error => { if (error.message === DID_NOT_ANSWER) silent(asked); throw error; });
}

// A visit opens a tab for each new site and leaves it, and a computer ran out
// of memory with 78 open. So past MAX_TABS pages, the oldest tabs a script
// opened here close. The person's own tabs, the one just opened and one a
// script is attached to never do.
const MAX_TABS = 12;
const opened = new Set();
async function capTabs(newest) {
  opened.add(newest);
  const pages = (await call('Target.getTargets')).targetInfos.filter(info => info.type === 'page');
  const open = new Map(pages.map(info => [info.targetId, info]));
  for (const id of opened) if (!open.has(id)) opened.delete(id);
  let over = pages.length - MAX_TABS;
  for (const id of [...opened]) {
    if (over <= 0) break;
    if (id === newest || open.get(id).attached) continue;
    opened.delete(id);
    over--;
    await call('Target.closeTarget', { targetId: id })
      .catch(error => console.error(`cdp: Target.closeTarget failed (${id}): ${error?.name ?? 'Error'}: ${error?.message ?? error}`));
  }
}
// One at a time, so two tabs opened together close no more than the cap says.
let capping = Promise.resolve();
const capped = newest => {
  if (newest) capping = capping.then(() => capTabs(newest)).catch(error => console.error(`cdp: capTabs failed: ${error?.name ?? 'Error'}: ${error?.message ?? error}`));
};

function fromChromium(message) {
  if (message.id !== undefined) {
    const own = internal.get(message.id);
    if (own) {
      internal.delete(message.id);
      return message.error ? own.reject(new Error(message.error.message)) : own.resolve(message.result);
    }
    const asked = pending.get(message.id);
    if (!asked) return;
    pending.delete(message.id);
    if (asked.method === 'Target.createTarget') capped(message.result?.targetId);
    if (message.result?.sessionId && asked.method === 'Target.attachToTarget') owners.set(message.result.sessionId, asked.client);
    return asked.client.send({ ...message, id: asked.id });
  }
  if (message.method === 'Target.detachedFromTarget') {
    const page = [...clients].find(client => client.session === message.params.sessionId);
    owners.delete(message.params.sessionId);
    if (page) return page.close();
  }
  // An event in a session goes to the client that owns it; a new session
  // opened in it (Target.setAutoAttach) belongs to that client too. An event
  // outside any session goes to every browser socket.
  if (message.sessionId) {
    const owner = owners.get(message.sessionId);
    if (!owner) return;
    if (message.method === 'Target.attachedToTarget') owners.set(message.params.sessionId, owner);
    return owner.send(message);
  }
  for (const client of clients) {
    if (client.session) continue;
    if (message.method === 'Target.attachedToTarget' && !owners.has(message.params.sessionId)) owners.set(message.params.sessionId, client);
    client.send(message);
  }
}

// --- One WebSocket client (RFC 6455, text frames, as DevTools uses).
function websocket(socket, head, onMessage, onClose) {
  let buffer = head, parts = [], closed = false;
  const frame = (opcode, payload) => {
    const length = payload.length;
    const header = length < 126 ? Buffer.from([0x80 | opcode, length])
      : length < 65536 ? Buffer.from([0x80 | opcode, 126, length >> 8, length & 255])
        : Buffer.concat([Buffer.from([0x80 | opcode, 127]), (() => { const b = Buffer.alloc(8); b.writeBigUInt64BE(BigInt(length)); return b; })()]);
    if (!socket.destroyed) socket.write(Buffer.concat([header, payload]));
  };
  const close = () => {
    if (closed) return;
    closed = true;
    frame(8, Buffer.alloc(0));
    socket.end();
    onClose();
  };
  const read = () => {
    while (buffer.length >= 2) {
      const fin = buffer[0] & 0x80, opcode = buffer[0] & 0x0f, masked = buffer[1] & 0x80;
      let length = buffer[1] & 0x7f, at = 2;
      if (length === 126) { if (buffer.length < 4) return; length = buffer.readUInt16BE(2); at = 4; }
      else if (length === 127) { if (buffer.length < 10) return; length = Number(buffer.readBigUInt64BE(2)); at = 10; }
      // A client's frames are masked; one that is not is no WebSocket client.
      if (!masked || length > 256 * 1024 * 1024) return close();
      if (buffer.length < at + 4 + length) return;
      const mask = buffer.subarray(at, at + 4);
      const payload = Buffer.from(buffer.subarray(at + 4, at + 4 + length));
      for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
      buffer = buffer.subarray(at + 4 + length);
      if (opcode === 8) return close();
      if (opcode === 9) { frame(10, payload); continue; }
      if (opcode === 10) continue;
      parts.push(payload);
      if (fin) { const text = Buffer.concat(parts).toString('utf8'); parts = []; onMessage(text); }
    }
  };
  socket.on('data', chunk => { buffer = Buffer.concat([buffer, chunk]); read(); });
  socket.on('close', () => { if (!closed) { closed = true; onClose(); } });
  socket.on('error', () => {});
  read();
  return { send: text => frame(1, Buffer.from(text)), close };
}

function client(socket, head, session) {
  const me = { session, sessions: new Set() };
  const ws = websocket(socket, head, text => {
    let message;
    try { message = JSON.parse(text); } catch { return; }
    if (typeof message?.id !== 'number' || typeof message.method !== 'string') return;
    // Only its own sessions: a page socket's, or ones it opened.
    if (message.sessionId !== undefined && owners.get(message.sessionId) !== me)
      return ws.send(JSON.stringify({ id: message.id, error: { code: -32001, message: 'No session with given id' } }));
    const id = ++next;
    pending.set(id, { client: me, id: message.id, method: message.method });
    const out = { ...message, id };
    if (session && message.sessionId === undefined) out.sessionId = session;
    if (!write(out)) { pending.delete(id); ws.send(JSON.stringify({ id: message.id, error: { code: -32000, message: 'the browser is not running' } })); }
  }, () => {
    clients.delete(me);
    for (const [id, asked] of pending) if (asked.client === me) pending.delete(id);
    for (const [id, owner] of owners) if (owner === me) { owners.delete(id); if (id !== session) call('Target.detachFromTarget', { sessionId: id }).catch(error => console.error(`cdp: Target.detachFromTarget failed (${id}): ${error?.name ?? 'Error'}: ${error?.message ?? error}`)); }
    if (session) call('Target.detachFromTarget', { sessionId: session }).catch(error => console.error(`cdp: Target.detachFromTarget failed (${session}): ${error?.name ?? 'Error'}: ${error?.message ?? error}`));
  });
  me.send = message => {
    // A page socket sees its own session's messages as Chromium's page socket sends them: without it.
    if (session && message.sessionId === session) { const { sessionId: _, ...rest } = message; message = rest; }
    ws.send(JSON.stringify(message));
  };
  me.close = () => ws.close();
  clients.add(me);
  return me;
}

// --- HTTP: the token first, compared in constant time.
function rest(url) {
  const [, given, ...path] = url.split('?')[0].split('/');
  const bytes = Buffer.from(given ?? '');
  if (bytes.length !== token.length || !timingSafeEqual(bytes, Buffer.from(token))) return null;
  return `/${path.join('/')}`;
}
let base = `127.0.0.1:${PORT}/${token}`;
const listed = info => ({ description: '', id: info.targetId, title: info.title, type: info.type, url: info.url,
  webSocketDebuggerUrl: `ws://${base}/devtools/page/${info.targetId}` });

const server = createServer(async (request, response) => {
  const path = rest(request.url);
  const answer = (status, body) => {
    response.writeHead(status, { 'content-type': typeof body === 'string' ? 'text/plain' : 'application/json' });
    response.end(typeof body === 'string' ? body : JSON.stringify(body));
  };
  // Whether or not the browser answers: a profile it cannot start on is one to forget.
  if (path === '/forget' && request.method === 'POST') {
    try { await forget(); } catch (error) { return answer(500, `the profile was not deleted: ${error?.code ?? error?.name ?? 'Error'}`); }
    return answer(200, 'forgotten');
  }
  if (!answered) return answer(503, gaveUp ? `the browser is not running: ${gaveUp}` : 'the browser is not running');
  if (path === null) return answer(404, 'Not found');
  try {
    if (path === '/json/version') {
      const version = await ask('Browser.getVersion');
      return answer(200, { Browser: version.product, 'Protocol-Version': version.protocolVersion, 'User-Agent': version.userAgent,
        webSocketDebuggerUrl: `ws://${base}/devtools/browser` });
    }
    if (path === '/json/list' || path === '/json') {
      const { targetInfos } = await ask('Target.getTargets');
      return answer(200, targetInfos.filter(info => info.type !== 'browser' && info.type !== 'tab').map(listed));
    }
    if (path === '/json/new' && request.method === 'PUT') {
      const url = decodeURIComponent(request.url.split('?')[1] ?? '') || 'about:blank';
      const { targetId } = await ask('Target.createTarget', { url });
      capped(targetId);
      const { targetInfo } = await ask('Target.getTargetInfo', { targetId });
      return answer(200, listed(targetInfo));
    }
    const close = path.match(/^\/json\/close\/([\w-]+)$/), activate = path.match(/^\/json\/activate\/([\w-]+)$/);
    if (close) { await ask('Target.closeTarget', { targetId: close[1] }); return answer(200, 'Target is closing'); }
    if (activate) { await ask('Target.activateTarget', { targetId: activate[1] }); return answer(200, 'Target activated'); }
  } catch (error) {
    const status = { 'the browser is not running': 503, [DID_NOT_ANSWER]: 504 }[error.message] ?? 404;
    return answer(status, error.message);
  }
  answer(404, 'Not found');
});

server.on('upgrade', async (request, socket, head) => {
  socket.on('error', () => {});
  if (!answered) return void socket.end('HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\n\r\n');
  const path = rest(request.url);
  const key = request.headers['sec-websocket-key'];
  const page = path?.match(/^\/devtools\/page\/([\w-]+)$/);
  if (!key || !(path === '/devtools/browser' || page)) return void socket.end('HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n');
  let session;
  if (page) {
    try { ({ sessionId: session } = await ask('Target.attachToTarget', { targetId: page[1], flatten: true })); } catch (error) {
      const status = error.message === DID_NOT_ANSWER ? '504 Gateway Timeout' : '404 Not Found';
      return void socket.end(`HTTP/1.1 ${status}\r\nConnection: close\r\n\r\n`);
    }
  }
  const accept = createHash('sha1').update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
  socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  const me = client(socket, head, session);
  if (session) owners.set(session, me);
});

// Whether the X display Chromium draws on answers: one of its sockets takes a
// connection, tried as X's clients do: /tmp/.X11-unix/X<n>, then the same
// name on Linux's abstract socket (Xvfb's only one when it can't write that
// folder), then TCP 6000 + n; host:<n> is TCP alone. With no DISPLAY there
// is none to wait for.
async function displayAnswers(display = process.env.DISPLAY) {
  if (!display) return true;
  const [, host, number] = display.match(/^([^:]*):(\d+)(?:\.\d+)?$/) ?? [];
  if (number === undefined) return false;
  const local = !host || host === 'unix';
  const tries = [
    ...(local ? [{ path: `/tmp/.X11-unix/X${number}` }, { path: `\0/tmp/.X11-unix/X${number}` }] : []),
    { host: local ? '127.0.0.1' : host, port: 6000 + Number(number) }
  ];
  for (const where of tries) if (await answers(where)) return true;
  return false;
}
const answers = where => new Promise(resolve => {
  const socket = connect(where);
  const done = answered => { socket.destroy(); resolve(answered); };
  socket.setTimeout(1000, () => done(false));
  socket.once('connect', () => done(true));
  socket.once('error', () => done(false));
});

// --- Chromium, started again when it closes. server.js readies the profile
// (stale locks cleared, marked cleanly exited, startup set to New Tab)
// and gives its flags. Chromium gets a fixed environment, never this
// process's own, which holds the token. It starts only once its display
// answers, and waits longer each time the display is missing or Chromium
// dies at once, so a broken screen is not a crash loop.
async function browse() {
  const { prepareProfile, chromiumArgs } = await import('./server.js');
  const waits = { display: FIRST_WAIT_MS, chromium: FIRST_WAIT_MS };
  const backOff = async (kind, why) => {
    console.error(`cdp: ${why}; trying again in ${(waits[kind] / 1000).toFixed(1)} s`);
    await pause(waits[kind]);
    waits[kind] = Math.min(waits[kind] * 2, LONGEST_WAIT_MS);
  };
  let silentStarts = 0;
  while (!stopping) {
    if (!(await displayAnswers())) { await backOff('display', `display ${process.env.DISPLAY} does not answer, so Chromium is not started`); continue; }
    waits.display = FIRST_WAIT_MS;
    const { restore, running } = prepareProfile();
    if (running) { await pause(FIRST_WAIT_MS); continue; }
    const began = Date.now();
    const child = spawn(chromium, [...chromiumArgs({ restore, noSandbox: flags['--no-sandbox'] === true }), '--remote-debugging-pipe'], {
      stdio: ['ignore', 'ignore', 'inherit', 'pipe', 'pipe'],
      env: Object.fromEntries(['PATH', 'HOME', 'USER', 'LOGNAME', 'DISPLAY', 'TZ'].filter(name => process.env[name] !== undefined)
        .map(name => [name, process.env[name]]))
    });
    const exited = new Promise(resolve => {
      child.once('exit', resolve);
      child.on('error', error => {
        console.error(`cdp: ${error.message}`);
        // A failed spawn has no child to wait for; a failed signal does.
        if (child.pid === undefined) resolve();
      });
    });
    pipe = child.stdio[3];
    browserProcess = child;
    browserExited = exited;
    let heard = false, missed = false;
    ask('Browser.getVersion', {}, START_MS).then(() => { heard = answered = true; console.log('cdp: the browser answered'); },
      error => { missed = error.message === DID_NOT_ANSWER; });
    let buffer = Buffer.alloc(0);
    child.stdio[4].on('data', chunk => {
      buffer = Buffer.concat([buffer, chunk]);
      for (let end = buffer.indexOf(0); end >= 0; end = buffer.indexOf(0)) {
        const text = buffer.subarray(0, end).toString('utf8');
        buffer = buffer.subarray(end + 1);
        try { fromChromium(JSON.parse(text)); } catch (error) {
          console.error(`cdp: failed to handle Chromium message: ${error?.name ?? 'Error'}`);
        }
      }
    });
    child.stdio[3].on('error', () => {});
    await exited;
    // The exit event can come before the last bytes of Browser.close's reply.
    if (stopping) return;
    pipe = null;
    browserProcess = null;
    browserExited = null;
    answered = false;
    for (const [id, own] of internal) { internal.delete(id); own.reject(new Error('the browser is not running')); }
    pending.clear();
    owners.clear();
    opened.clear();
    for (const each of [...clients]) each.close();
    if (heard) silentStarts = 0;
    else if (missed && ++silentStarts >= SILENT_STARTS) {
      gaveUp = `Chromium started ${silentStarts} times in a row and its DevTools never answered within ${START_MS / 1000} s, so it is not started again until the computer restarts`;
      console.error(`cdp: gave up: ${gaveUp}`);
      return;
    }
    if (heard && Date.now() - began >= HEALTHY_MS) { waits.chromium = FIRST_WAIT_MS; await pause(FIRST_WAIT_MS); }
    else if (missed) await backOff('chromium', `Chromium did not answer within ${START_MS / 1000} s of starting (${silentStarts} of ${SILENT_STARTS} times)`);
    else await backOff('chromium', 'Chromium closed soon after it started');
  }
}

// Forgetting the browser (forget.mjs, for the person who asks to sign out of
// everything on the screen): Chromium is stopped, the profile it starts on,
// with its sign-ins and cookies, is deleted, and browse() starts it again on a
// new one, as it does a Chromium that closed. That folder only, server.js's
// CHROMIUM_PROFILE_DIR (the entrypoint's /home/browser/.config/chromium): a
// caller names none. Killed, Chromium writes nothing back. browse() goes on
// only after a wait (a timer), so the folder is gone before the next start.
async function forget() {
  const { CHROMIUM_PROFILE_DIR } = await import('./server.js');
  const child = browserProcess;
  if (child && child.exitCode === null && child.signalCode === null) {
    const closed = once(child, 'exit');
    child.kill('SIGKILL');
    await closed;
  }
  rmSync(CHROMIUM_PROFILE_DIR, { recursive: true, force: true });
}

// Stopping the guest (agent/guest/entrypoint.sh sends TERM, and keeps Xvfb up
// meanwhile): Chromium is asked to close over the pipe, which saves its
// profile, and this waits for both the reply and its exit, starting no other.
// One that does not close within 8 s is sent TERM, then KILL 2 s later, inside
// the entrypoint's 12 s for this process.
async function within(promise, ms) {
  let timer;
  try {
    return await Promise.race([promise.then(() => true, () => false),
      new Promise(resolve => { timer = setTimeout(resolve, ms, false); })]);
  } finally {
    clearTimeout(timer);
  }
}

async function shutdown() {
  if (stopping) return;
  stopping = true;
  const child = browserProcess, exited = browserExited;
  if (child && exited) {
    // A reply starts the close; only the child's exit means its profile is saved.
    if (!await within(Promise.all([call('Browser.close'), exited]), 8000)) {
      if (child.kill('SIGTERM')) console.warn('cdp: sending TERM to Chromium');
      if (!await within(exited, 2000) && child.kill('SIGKILL')) console.warn('cdp: sending KILL to Chromium');
      await exited;
    }
  }
  process.exit(0);
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);

// The port is held from boot for as long as this runs, so nothing else can
// take it while Chromium restarts and be sent what a filler fills.
server.listen(PORT, '127.0.0.1', () => {
  const { port } = server.address();
  base = `127.0.0.1:${port}/${token}`;
  console.log(`cdp listening on 127.0.0.1:${port}`);
  browse().catch(error => { console.error(`cdp: ${error.message}`); process.exit(1); });
});
