// A real Chromium over CDP standing in for the screen's browser, local https
// servers for the sites (*.example.com and *.example.org mapped to loopback, a
// throwaway self-signed certificate), and a stand-in Sprite: this machine
// running the guest scripts. Only the Sprite's exec is a stand-in; the
// browser, the pages and the scripts are the real ones. On a Sprite the shared
// folder is /home/agent/browser-files; here it is <home>/browser-files, which
// this stand-in names to upload.mjs as the Sprite's browser spawner names its
// own (--shared, agent/guest/spawner.mjs).
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, readFile } from 'node:fs/promises';
import { createServer } from 'node:https';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { privateDir, spawnGroup, stopGroup } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

const GUEST = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest');
export const CHROMIUM = [process.env.CHROME_BIN, '/usr/bin/chromium', '/usr/bin/chromium-browser', '/usr/bin/google-chrome', '/usr/bin/google-chrome-stable']
  .find(path => path && existsSync(path));
export const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
export const text = result => result.output.map(part => part.text).join('');

// The sites' pages:
//   /paint/<colour>  a page in one colour that says which cookies it was sent
//   /sign-in         a sign-in form that sets a cookie
//   /moved           a redirect to another site
//   /popup           a button that opens /paint/ff00ff with window.open
//   /upload          a file field labelled Statement, whose page title reads back the file's name and size
//   anything else    a sign-in form
function page(request, response, port) {
  const host = request.headers.host.split(':')[0];
  response.setHeader('content-type', 'text/html');
  const paint = request.url.match(/^\/paint\/([0-9a-f]{6})$/);
  if (paint) return response.end(`<title>${paint[1]} on ${host}</title><body style="margin:0;background:#${paint[1]}">cookies: ${request.headers.cookie ?? 'none'}`);
  if (request.url === '/moved') return response.writeHead(302, { location: `https://landing.example.org:${port}/paint/ff00ff` }).end();
  if (request.url === '/popup') return response.end('<title>Documents</title><button id="open" style="width:400px;height:200px" ' +
    'onclick="window.open(\'/paint/ff00ff\')">Open the statement</button>');
  if (request.url === '/upload') return response.end('<title>Upload</title><form><label for="doc">Statement</label> <input type="file" id="doc">' +
    '<input type="text" id="note"></form><script>doc.onchange = () => { document.title = doc.files[0].name + " " + doc.files[0].size; };</script>');
  if (request.url === '/sign-in') response.setHeader('set-cookie', 'session=maya; Secure; Path=/');
  response.end(`<title>Sign in to ${host}</title><form><input type="text" name="user"><input type="password" name="pass"></form>`);
}

export const chromiumFlags = (profile, mapping = []) => [
  '--headless=new', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage',
  '--no-first-run', '--no-default-browser-check',
  `--user-data-dir=${profile}`, '--remote-debugging-address=127.0.0.1', '--remote-debugging-port=0',
  ...mapping, 'about:blank'
];

// The browser's DevTools address, once Chromium has written its port into
// the profile. Chromium creates DevToolsActivePort before it writes the port
// in; read early, the address has no port and every call goes to port 80.
// When given the browser process (and optional abort signal), an exit or
// signal fails at once with stderr instead of polling out the full 10 s.
export async function devToolsAddress(profile, { tries = 200, child, signal, sleep = pause, stderr = () => '' } = {}) {
  const portFile = join(profile, 'DevToolsActivePort');
  const devToolsPort = async () => existsSync(portFile) &&
    (await readFile(portFile, 'utf8')).match(/^\d+\n/)?.[0].trim();
  const note = () => { const tail = stderr().trim(); return tail ? `\n${tail}` : ''; };
  let closed = Boolean(child && (child.exitCode !== null || child.signalCode !== null) && (!child.stderr || child.stderr.readableEnded));
  const onClose = () => { closed = true; };
  child?.once('close', onClose);
  child?.once('error', onClose);
  const exited = () => {
    if (!closed) return;
    throw new Error(`browser debug port did not come up: browser exited (code ${child.exitCode ?? 'none'}, signal ${child.signalCode ?? 'none'})${note()}`);
  };
  const wait = () => new Promise(resolve => {
    let timer;
    const done = () => {
      clearTimeout(timer);
      child?.off('close', done);
      child?.off('error', done);
      signal?.removeEventListener('abort', done);
      resolve();
    };
    child?.once('close', done);
    child?.once('error', done);
    signal?.addEventListener('abort', done, { once: true });
    if (sleep === pause) timer = setTimeout(done, 50);
    else Promise.resolve(sleep(50)).then(done, done);
  });
  try {
    for (let i = 0; i < tries; i++) {
      const port = await devToolsPort();
      if (port) return `http://127.0.0.1:${port}`;
      exited();
      if (signal?.aborted) throw new Error(`browser debug port did not come up: aborted before port in ${portFile}${note()}`);
      await wait();
    }
    const port = await devToolsPort();
    if (port) return `http://127.0.0.1:${port}`;
    exited();
    throw new Error(`browser debug port did not come up: no port in ${portFile} after ${tries * 50} ms${note()}`);
  } finally {
    child?.off('close', onClose);
    child?.off('error', onClose);
  }
}

export async function screen(t) {
  assert.ok(CHROMIUM, 'these tests need Chromium (set CHROME_BIN)');
  const dir = await privateDir('omakase-same-tab-');
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', join(dir, 'key.pem'), '-out', join(dir, 'cert.pem'),
    '-days', '1', '-subj', '/CN=example.com', '-addext', 'subjectAltName=DNS:*.example.com'], { stdio: 'ignore' });
  let port;
  const site = createServer({ key: await readFile(join(dir, 'key.pem')), cert: await readFile(join(dir, 'cert.pem')) }, (request, response) => page(request, response, port));
  await new Promise(resolve => site.listen(0, '127.0.0.1', resolve));
  port = site.address().port;
  const mapping = [`--host-resolver-rules=MAP *.example.com 127.0.0.1:${port}, MAP *.example.org 127.0.0.1:${port}`, '--ignore-certificate-errors'];
  const profile = join(dir, 'profile');
  const child = spawnGroup(t, CHROMIUM, chromiumFlags(profile, mapping), { stdio: ['ignore', 'ignore', 'pipe'] });
  let said = '';
  child.stderr.on('data', chunk => { said = (said + chunk).slice(-4000); });
  t.after(() => { site.closeAllConnections?.(); site.close(); });
  const cdp = await devToolsAddress(profile, { child, signal: t.signal, stderr: () => said });
  const home = join(dir, 'home');
  const shared = join(home, 'browser-files');
  await mkdir(shared, { recursive: true });

  const pages = async () => (await (await fetch(`${cdp}/json/list`)).json()).filter(tab => tab.type === 'page');
  // DevTools answers before Chromium has listed its first tab; on a busy
  // machine a test that takes the person's tab at once would find none.
  await waitFor(async () => (await pages()).length > 0, 10000, 'chrome page tab not up');
  const call = async (tab, method, params = {}) => {
    const socket = new WebSocket(tab.webSocketDebuggerUrl);
    await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
    try {
      const crashed = method === 'Page.crash';
      if (crashed) socket.send(JSON.stringify({ id: 0, method: 'Inspector.enable' }));
      socket.send(JSON.stringify({ id: 1, method, params }));
      return await waitFor(
        new Promise((resolve, reject) => {
          socket.onmessage = event => {
            const message = JSON.parse(event.data);
            if (message.id === 1) resolve(message);
            else if (crashed && message.method === 'Inspector.targetCrashed') resolve(message);
          };
          socket.onclose = () => { if (crashed) resolve(null); else reject(new Error(`CDP ${method} socket closed before reply`)); };
        }),
        5000,
        `CDP ${method} did not reply`
      );
    } finally {
      socket.close();
    }
  };

  const exec = (argv, options) => new Promise(resolve => {
    let [program, ...args] = argv;
    if (program === 'node' && args[0]?.startsWith('/opt/agent/')) args = [join(GUEST, args[0].slice('/opt/agent/'.length)), ...args.slice(1)];
    if (program === 'node' && args[0] === join(GUEST, 'upload.mjs')) args = [...args, '--shared', shared];
    if (program === 'node') program = process.execPath;
    else if (['chromium', 'chromium-browser', 'google-chrome'].includes(program)) { program = CHROMIUM; args = [...mapping, ...args]; }
    const child = spawnGroup(t, program, args, { cwd: home, env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: cdp, ...options.env } });
    child.stdout.on('data', chunk => options.onOutput?.(String(chunk), ctx, { stream: 'stdout' }));
    child.stderr.on('data', chunk => options.onOutput?.(String(chunk), ctx, { stream: 'stderr' }));
    const timer = setTimeout(() => { stopGroup(child); resolve({ ok: false, error: { code: 'timeout', message: `timeout:${options.timeout}` } }); }, (options.timeout ?? 60) * 1000);
    child.on('error', error => { clearTimeout(timer); resolve({ ok: false, error: { code: 'spawn_error', message: error.message } }); });
    child.on('close', code => { clearTimeout(timer); resolve({ ok: true, value: { exitCode: code } }); });
  });
  const env = {
    id: 'sprites:as-test-b1-c3', cwd: home, exec, onScreen: exec,
    createDir: async path => { await mkdir(path, { recursive: true }); return { ok: true }; },
    readBinaryFile: async path => { try { return { ok: true, value: await readFile(path) }; } catch (error) { return { ok: false, error }; } }
  };
  // A screenshot's colour at its centre, read by the browser itself.
  const colour = async (tab, jpeg) => (await call(tab, 'Runtime.evaluate', { awaitPromise: true, returnByValue: true, expression: `new Promise(resolve => {
    const image = new Image();
    image.onload = () => { const canvas = document.createElement('canvas'); canvas.width = image.width; canvas.height = image.height;
      const context = canvas.getContext('2d'); context.drawImage(image, 0, 0);
      resolve([...context.getImageData(image.width >> 1, image.height >> 1, 1, 1).data.slice(0, 3)]); };
    image.src = 'data:image/jpeg;base64,${jpeg}'; })` }))?.result?.result?.value;
  // Each page's window, by the browser's own account.
  const windows = async () => {
    const browser = { webSocketDebuggerUrl: (await (await fetch(`${cdp}/json/version`)).json()).webSocketDebuggerUrl };
    const each = new Map();
    for (const page of await pages()) each.set(page.id, (await call(browser, 'Browser.getWindowForTarget', { targetId: page.id }))?.result?.windowId);
    return each;
  };
  // What a tab's page says: visible or hidden, and an expression's value.
  const evaluate = (tab, expression, options) => evaluatePage(tab, expression, options);
  const navigate = (tab, url, options) => navigatePage(tab, url, options);
  const waitForTarget = (predicate, action, options) => waitForBrowserTarget(cdp, predicate, action, options);
  const closeTarget = (targetId, options) => closeBrowserTarget(cdp, targetId, options);
  const crash = (tab, options) => crashPage(tab, options);
  const activate = (tab, options) => activatePage(cdp, tab, options);
  const loaded = (tab, options) => waitForPageLoad(tab, options);
  return { port, home, shared, cdp, api: { env }, pages, call, colour, windows, evaluate, navigate, waitForTarget, closeTarget, crash, activate, loaded };
}

// The one bound on a page's load: past a fresh browser's first page on a loaded
// CI host (over 15 s), well inside the suite's 300 s a test.
const NAVIGATE_LOAD_MS = 60000;

// Navigate a tab over CDP and wait for Page.loadEventFired instead of racing
// fixed sleeps after Page.navigate returns. Fails loudly on navigation errorText,
// socket close, or the bound, naming the URL and the wait; never retries.
export async function navigatePage(tab, url, { timeoutMs = NAVIGATE_LOAD_MS } = {}) {
  const socket = new WebSocket(tab.webSocketDebuggerUrl);
  const waiting = new Map();
  let next = 0, navigating = false, loaded = false;
  const load = Promise.withResolvers();
  load.promise.catch(() => {});
  const fail = error => {
    for (const { reject } of waiting.values()) reject(error);
    waiting.clear();
    if (!loaded) load.reject(error);
  };
  const timer = setTimeout(() => {
    fail(new Error(`Page.navigate to ${url} did not finish loading within ${timeoutMs} ms`));
    socket.close();
  }, timeoutMs);
  timer.unref();
  socket.addEventListener('message', event => {
    const message = JSON.parse(event.data);
    if (message.id && waiting.has(message.id)) {
      const { resolve, reject } = waiting.get(message.id);
      waiting.delete(message.id);
      message.error ? reject(new Error(message.error.message)) : resolve(message.result);
    } else if (navigating && message.method === 'Page.loadEventFired') {
      loaded = true;
      load.resolve();
    }
  });
  socket.addEventListener('error', () => fail(new Error(`DevTools socket error navigating to ${url}`)));
  socket.addEventListener('close', () => {
    if (!loaded) fail(new Error(`DevTools socket closed before ${url} finished loading`));
  });
  try {
    await new Promise((resolve, reject) => {
      socket.addEventListener('open', resolve, { once: true });
      socket.addEventListener('error', () => reject(new Error(`DevTools socket could not open for ${url}`)), { once: true });
    });
    const send = (method, params = {}) => new Promise((resolve, reject) => {
      const id = ++next;
      waiting.set(id, { resolve, reject });
      socket.send(JSON.stringify({ id, method, params }));
    });
    await send('Page.enable');
    navigating = true;
    const reply = await send('Page.navigate', { url });
    if (reply?.errorText) {
      const error = new Error(`Page.navigate to ${url} failed (${reply.errorText})`);
      error.errorText = reply.errorText;
      throw error;
    }
    if (!loaded) await load.promise;
    return reply;
  } finally {
    clearTimeout(timer);
    socket.close();
  }
}

// Run one Runtime.evaluate over CDP and fail loudly on CDP errors, socket
// close, or timeout instead of silently returning undefined.
export async function evaluatePage(tab, expression, { timeoutMs = 5000, awaitPromise = false } = {}) {
  const socket = new WebSocket(tab.webSocketDebuggerUrl);
  const done = Promise.withResolvers();
  const timer = setTimeout(() => {
    done.reject(new Error(`Runtime.evaluate timed out after ${timeoutMs} ms`));
    socket.close();
  }, timeoutMs);
  timer.unref();
  socket.addEventListener('message', event => {
    const message = JSON.parse(event.data);
    if (message.id !== 1) return;
    if (message.error) done.reject(new Error(`Runtime.evaluate failed: ${message.error.message}`));
    else done.resolve(message.result?.result?.value);
  });
  socket.addEventListener('error', () => done.reject(new Error('DevTools socket error during Runtime.evaluate')));
  socket.addEventListener('close', () => done.reject(new Error('DevTools socket closed before Runtime.evaluate answered')));
  try {
    await new Promise((resolve, reject) => {
      socket.addEventListener('open', resolve, { once: true });
      socket.addEventListener('error', () => reject(new Error('DevTools socket could not open for Runtime.evaluate')), { once: true });
    });
    socket.send(JSON.stringify({ id: 1, method: 'Runtime.evaluate', params: { expression, returnByValue: true, ...(awaitPromise ? { awaitPromise: true } : {}) } }));
    return await done.promise;
  } finally {
    clearTimeout(timer);
    socket.close();
  }
}

async function withCdpSocket(wsUrl, { timeoutMs = 10000, label = 'CDP event' } = {}, fn) {
  const socket = new WebSocket(wsUrl);
  const waiting = new Map(), watchers = new Set();
  let next = 0, closed = false;
  const failAll = error => {
    closed = true;
    for (const { reject } of waiting.values()) reject(error);
    waiting.clear();
    for (const watcher of watchers) watcher.reject(error);
    watchers.clear();
  };
  const timer = setTimeout(() => {
    failAll(new Error(`${label} timed out after ${timeoutMs} ms`));
    socket.close();
  }, timeoutMs);
  timer.unref();
  socket.addEventListener('message', event => {
    const message = JSON.parse(event.data);
    if (message.id && waiting.has(message.id)) {
      const { resolve, reject } = waiting.get(message.id);
      waiting.delete(message.id);
      message.error ? reject(new Error(message.error.message)) : resolve(message.result);
      return;
    }
    for (const watcher of [...watchers]) {
      if (watcher.match(message)) {
        watchers.delete(watcher);
        watcher.resolve(message);
      }
    }
  });
  socket.addEventListener('error', () => failAll(new Error(`DevTools socket error during ${label}`)));
  socket.addEventListener('close', () => failAll(new Error(`DevTools socket closed before ${label}`)));
  try {
    await new Promise((resolve, reject) => {
      socket.addEventListener('open', resolve, { once: true });
      socket.addEventListener('error', () => reject(new Error(`DevTools socket could not open for ${label}`)), { once: true });
    });
    const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
      if (closed) return reject(new Error(`DevTools socket closed before ${method}`));
      const id = ++next;
      waiting.set(id, { resolve, reject });
      socket.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    });
    const waitForEvent = match => new Promise((resolve, reject) => watchers.add({ match, resolve, reject }));
    return await fn({ send, waitForEvent, socket });
  } finally {
    clearTimeout(timer);
    socket.close();
  }
}

async function withBrowserCdp(cdp, options, fn) {
  const { webSocketDebuggerUrl } = await (await fetch(`${cdp}/json/version`)).json();
  return withCdpSocket(webSocketDebuggerUrl, options, fn);
}

const isTargetMatch = (predicate, message) =>
  (message.method === 'Target.targetCreated' || message.method === 'Target.targetInfoChanged') &&
  message.params?.targetInfo && predicate(message.params.targetInfo);

/**
 * Subscribe to Target discovery events, optionally trigger `action`, and resolve
 * with the matching TargetInfo as soon as Chromium creates or updates it.
 */
export function waitForBrowserTarget(cdp, predicate, action, { timeoutMs = 10000, label = 'target creation' } = {}) {
  return withBrowserCdp(cdp, { timeoutMs, label }, async ({ send, waitForEvent }) => {
    const matched = waitForEvent(message => isTargetMatch(predicate, message));
    await send('Target.setDiscoverTargets', { discover: true });
    if (action) await action({ send });
    return (await matched).params.targetInfo;
  });
}

const LOAD_READY_EXPR = "document.readyState === 'complete' ? true : new Promise(r => window.addEventListener('load', () => r(true), { once: true }))";

/** Wait for a page target's document load event (or return at once if already complete). */
export function waitForPageLoad(tab, { timeoutMs = 10000 } = {}) {
  return evaluatePage(tab, LOAD_READY_EXPR, { timeoutMs, awaitPromise: true });
}

/**
 * Wait for a target (such as an out-of-process iframe) to appear and finish
 * firing its document load event.
 */
export function waitForFrameReady(cdp, predicate, { timeoutMs = 10000, label = 'frame load' } = {}) {
  return withBrowserCdp(cdp, { timeoutMs, label }, async ({ send, waitForEvent }) => {
    const matched = waitForEvent(message => isTargetMatch(predicate, message));
    await send('Target.setDiscoverTargets', { discover: true });
    const targetInfo = (await matched).params.targetInfo;
    const { sessionId } = await send('Target.attachToTarget', { targetId: targetInfo.targetId, flatten: true });
    await send('Runtime.evaluate', { awaitPromise: true, returnByValue: true, expression: LOAD_READY_EXPR }, sessionId);
    return targetInfo;
  });
}

/** Close a DevTools target and wait for Target.targetDestroyed. */
export function closeBrowserTarget(cdp, targetId, { timeoutMs = 10000 } = {}) {
  return withBrowserCdp(cdp, { timeoutMs, label: `closing target ${targetId}` }, async ({ send, waitForEvent }) => {
    const destroyed = waitForEvent(message => message.method === 'Target.targetDestroyed' && message.params?.targetId === targetId);
    await send('Target.setDiscoverTargets', { discover: true });
    const response = await fetch(`${cdp}/json/close/${targetId}`);
    if (!response.ok) throw new Error(`DevTools /json/close/${targetId} returned ${response.status}`);
    await destroyed;
  });
}

/** Crash a page target and wait for Inspector.targetCrashed (or target socket close). */
export async function crashPage(tab, { timeoutMs = 10000 } = {}) {
  let crashing = false;
  try {
    await withCdpSocket(tab.webSocketDebuggerUrl, { timeoutMs, label: 'Page.crash' }, async ({ send, waitForEvent }) => {
      await send('Inspector.enable');
      const crashed = waitForEvent(message => message.method === 'Inspector.targetCrashed');
      crashing = true;
      // Page.crash kills the renderer without always sending an RPC reply; surface real protocol errors while awaiting Inspector.targetCrashed.
      const crashRpc = send('Page.crash').catch(error => {
        if (!/socket closed/.test(error.message)) throw error;
      });
      await Promise.race([crashed, crashRpc.then(() => crashed)]);
    });
  } catch (error) {
    if (!crashing || !/DevTools socket closed before Page\.crash/.test(error.message)) throw error;
  }
}

/** Activate a tab and wait for its page visibilityState to become visible. */
export async function activatePage(cdp, tab, { timeoutMs = 10000 } = {}) {
  const visible = evaluatePage(
    tab,
    "document.visibilityState === 'visible' ? 'visible' : new Promise(r => document.addEventListener('visibilitychange', () => { if (document.visibilityState === 'visible') r('visible'); }))",
    { timeoutMs, awaitPromise: true }
  );
  const response = await fetch(`${cdp}/json/activate/${tab.id}`);
  if (!response.ok) throw new Error(`DevTools /json/activate/${tab.id} returned ${response.status}`);
  return visible;
}
