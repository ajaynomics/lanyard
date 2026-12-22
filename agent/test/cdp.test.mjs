// agent/guest/cdp.mjs against a real Chromium on its pipe (#60): DevTools
// answers only under its token; visit.mjs and fill.mjs work through it as
// they did on Chromium's own port; and it holds its port while Chromium
// restarts. A local https server stands in for the site (every name mapped
// to loopback, a throwaway self-signed certificate).
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFile, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { existsSync } from 'node:fs';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { createServer } from 'node:https';
import { createServer as createTcpServer } from 'node:net';
import { join, dirname } from 'node:path';
import { setTimeout as pause } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { absentPort } from './absent-port.mjs';
import { listenCdpPort, privateDir, spawnGroup } from './processes.mjs';
import { waitForFrameReady } from './real-browser.mjs';
import { waitFor as waitForReply } from './wait-for.mjs';

const GUEST = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest');
const CHROMIUM = [process.env.CHROME_BIN, '/usr/bin/chromium', '/usr/bin/chromium-browser', '/usr/bin/google-chrome', '/usr/bin/google-chrome-stable']
  .find(path => path && existsSync(path));
const PASSWORD = 'example-test-pass';
const TOKEN = 'b'.repeat(64);
async function waitFor(signal, check, message) {
  try {
    for (;;) {
      const value = await check(signal);
      if (value) return value;
      await pause(100, undefined, { signal });
    }
  } catch (error) {
    if (signal.aborted) throw new Error(message(), { cause: error });
    throw error;
  }
}

async function devtools(t) {
  assert.ok(CHROMIUM, 'these tests need Chromium (set CHROME_BIN)');
  // cdp.mjs refuses root, as a Sprite never runs it so; a runner that is
  // root (CI's) runs it as nobody, in a folder of nobody's outside the
  // tests' own, which is root's alone.
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-cdp-')) : await privateDir('omakase-cdp-');
  // Chromium may still be writing its profile as its process group dies.
  if (root) t.after(() => rm(dir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }));
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', join(dir, 'key.pem'), '-out', join(dir, 'cert.pem'),
    '-days', '1', '-subj', '/CN=example.com'], { stdio: 'ignore' });
  const site = createServer({ key: await readFile(join(dir, 'key.pem')), cert: await readFile(join(dir, 'cert.pem')) }, (request, response) => {
    response.setHeader('content-type', 'text/html');
    if (request.url === '/outer') return response.end('<title>Outer</title><input name="q"><iframe src="https://signin.other.example/" style="width:400px;height:200px"></iframe>');
    response.end(`<title>Sign in to ${request.headers.host.split(':')[0]}</title><form><input type="text" name="user"><input type="password" name="pass"></form>`);
  });
  await new Promise(resolve => site.listen(0, '127.0.0.1', resolve));
  // cdp.mjs starts "chromium" with server.js's flags and the pipe; headless
  // here, and every name mapped to the site. Each start is recorded, and
  // Chromium's output joins cdp.mjs's, for a failure to show.
  const wrapper = join(dir, 'chromium'), starts = join(dir, 'starts');
  // A test that holds a restart (holdRestart) makes a start wait on its pipe, however long a loaded runner takes.
  const hold = join(dir, 'hold');
  await writeFile(wrapper, `#!/bin/sh\necho "start $$ $(date +%s.%N)" >> '${starts}'\n` +
    `if [ -p '${hold}' ]; then echo 'fake chromium: holding this start' >&2; read go < '${hold}'; fi\n` +
    `exec ${CHROMIUM} --headless=new --ignore-certificate-errors --disable-features=HttpsUpgrades ` +
    `'--host-resolver-rules=MAP * 127.0.0.1:${site.address().port}' "$@" >&2\n`, { mode: 0o755 });
  const home = join(dir, 'home');
  await mkdir(home);
  const user = root ? { uid: 65534, gid: 65534 } : {};
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const cdp = spawnGroup(t, process.execPath, [join(GUEST, 'cdp.mjs'), '--port', '0', '--chromium', wrapper, '--no-sandbox'], { ...user,
    env: { PATH: '/usr/bin:/bin', HOME: home, SPRITE_CDP_TOKEN: TOKEN, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') },
    stdio: ['ignore', 'pipe', 'pipe']
  });
  // What cdp.mjs and Chromium said: the tail, for a failure to show, and a count of each awaited line, for a test to
  // go on when it is said rather than after a while.
  let said = '', partial = '';
  const heard = new Map(), awaiting = [];
  const hear = chunk => {
    said = (said + chunk).slice(-8000);
    const lines = (partial + chunk).split('\n');
    partial = lines.pop();
    for (const line of lines) for (const text of ['cdp: the browser answered', 'fake chromium: holding this start']) {
      if (line.includes(text)) heard.set(text, (heard.get(text) ?? 0) + 1);
    }
    for (const each of [...awaiting]) if ((heard.get(each.text) ?? 0) >= each.times) { awaiting.splice(awaiting.indexOf(each), 1); each.resolve(); }
  };
  const waitToHear = (text, times = 1) => (heard.get(text) ?? 0) >= times ? Promise.resolve() : new Promise(resolve => awaiting.push({ text, times, resolve }));
  cdp.stdout.on('data', hear);
  cdp.stderr.on('data', hear);
  const port = await listenCdpPort(cdp);
  const started = async () => (await readFile(starts, 'utf8').catch(error => {
    if (error.code === 'ENOENT') return '';
    throw error;
  })).split('\n').filter(Boolean);
  const output = async () => `cdp port: ${port}\nChromium's starts:\n${(await started()).join('\n')}\ncdp.mjs and Chromium said:\n${said}`;
  t.after(() => { execFile('pkill', ['-KILL', '-f', join(dir, 'profile')], () => {}); site.closeAllConnections?.(); site.close(); });
  const base = `http://127.0.0.1:${port}/${TOKEN}`;
  const pages = async signal => {
    const response = await fetch(`${base}/json/list`, { signal });
    if (response.status === 503) { await response.text(); return []; }
    assert.equal(response.status, 200, 'DevTools did not list its pages');
    return (await response.json()).filter(target => target.type === 'page');
  };
  const initialPages = await waitFor(AbortSignal.timeout(20_000), async signal => {
    const list = await pages(signal).catch(error => {
      if (error.cause?.code === 'ECONNREFUSED') return [];
      throw error;
    });
    return list.length && list;
  }, () => `DevTools never listed a page; cdp.mjs and Chromium said:\n${said}`);
  const script = (name, args, env = {}) => new Promise(resolve => execFile(process.execPath, [join(GUEST, name), ...args],
    { env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: base, ...env } }, (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout, stderr })));
  const holdRestart = () => execFileSync('mkfifo', [hold]);
  const releaseRestart = () => writeFile(hold, 'go\n');
  return { port, base, home, script, pages, initialPages, started, output, heard: waitToHear, holdRestart, releaseRestart };
}

// One message on a DevTools socket, and the reply to it.
async function call(address, method, params = {}) {
  const socket = new WebSocket(address);
  await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = () => reject(new Error('refused')); });
  try {
    socket.send(JSON.stringify({ id: 7, method, params }));
    return await waitForReply(
      new Promise(resolve => { socket.onmessage = event => { const message = JSON.parse(event.data); if (message.id === 7) resolve(message); }; }),
      5000,
      `CDP ${method} did not reply`
    );
  } finally {
    socket.close();
  }
}

test('DevTools answers only under its token; visit.mjs and fill.mjs work through it, and the filled value is the browser\'s alone', async t => {
  const browser = await devtools(t);
  for (const path of ['/json/version', '/json/list', `/${'a'.repeat(64)}/json/list`, `/${TOKEN.slice(1)}/json/list`]) {
    const response = await fetch(`http://127.0.0.1:${browser.port}${path}`);
    assert.equal(response.status, 404, path);
  }
  await assert.rejects(call(`ws://127.0.0.1:${browser.port}/devtools/browser`, 'Browser.getVersion'), /refused/);

  const visited = await browser.script('visit.mjs', ['https://login.example.com/']);
  assert.equal(visited.code, 0, visited.stdout);
  assert.equal(JSON.parse(visited.stdout).title, 'Sign in to login.example.com');
  const filled = await browser.script('fill.mjs', [], { AGENT_SIGN_IN: JSON.stringify({ host: 'login.example.com', username: 'maya', password: PASSWORD }) });
  assert.deepEqual(JSON.parse(filled.stdout), { ok: true, filled: ['username', 'password'], url: 'https://login.example.com/' });

  // With the token, a page's socket is that page's, as on Chromium's own port: no session in what it is sent.
  const visitTab = (await readFile(join(browser.home, '.visit-tab'), 'utf8')).trim();
  const tab = (await (await fetch(`${browser.base}/json/list`)).json()).find(each => each.id === visitTab);
  assert.match(tab.webSocketDebuggerUrl, new RegExp(`^ws://127\\.0\\.0\\.1:${browser.port}/${TOKEN}/devtools/page/`));
  const reply = await call(tab.webSocketDebuggerUrl, 'Runtime.evaluate', { expression: 'document.querySelector("[type=password]").value', returnByValue: true });
  assert.deepEqual(Object.keys(reply).sort(), ['id', 'result']);
  assert.equal(reply.result.result.value, PASSWORD);
});

// Each step waits for what it waits on (a line cdp.mjs or the fake says, a page listed), never for a while: a loaded
// runner takes as long as it takes, and the test runner's own limit ends a hang.
test('it holds its port while Chromium restarts, and serves the new one', async t => {
  const browser = await devtools(t);
  const signal = new AbortController().signal; // never aborted: no deadline of the test's own
  await browser.heard('cdp: the browser answered');
  const { webSocketDebuggerUrl } = await (await fetch(`${browser.base}/json/version`)).json();
  assert.equal(webSocketDebuggerUrl, `ws://127.0.0.1:${browser.port}/${TOKEN}/devtools/browser`);
  const socket = new WebSocket(webSocketDebuggerUrl);
  t.after(() => socket.close());
  await once(socket, 'open');
  browser.holdRestart();
  socket.send(JSON.stringify({ id: 7, method: 'Browser.close' }));
  // A failure says what cdp.mjs and Chromium said, so it shows whether the
  // new browser died or hung (#575).
  try {
    // Between the browsers, held there for as long as the test likes, the port is still cdp.mjs's: it answers 503,
    // where a refused connection would fail the test.
    await browser.heard('fake chromium: holding this start');
    const between = await fetch(`${browser.base}/json/version`);
    await between.text();
    assert.equal(between.status, 503, 'the port is held while Chromium restarts');
    await browser.releaseRestart();
    // A reply alone could still be from the browser we just closed: the visit
    // waits for the new browser's answer and a page of its own.
    await browser.heard('cdp: the browser answered', 2);
    const oldIds = new Set(browser.initialPages.map(page => page.id));
    await waitFor(signal, async signal => {
      const pages = await browser.pages(signal);
      return pages.length && pages.every(page => !oldIds.has(page.id));
    }, () => 'DevTools never listed a page from the replacement Chromium');
    const visited = await browser.script('visit.mjs', ['https://again.example.com/']);
    assert.equal(visited.code, 0, `visit.mjs failed on the new Chromium:\n${visited.stderr}`);
    assert.equal(JSON.parse(visited.stdout).title, 'Sign in to again.example.com');
  } catch (error) {
    error.message += `\n${await browser.output()}`;
    throw error;
  }
});

// Another site's frame runs in its own process, reached as its own session
// (Target.setAutoAttach), which belongs to the socket that opened it.
test('fill.mjs fills another site\'s sign-in frame through it', async t => {
  const browser = await devtools(t);
  const visited = await browser.script('visit.mjs', ['https://www.example.com/outer']);
  assert.equal(JSON.parse(visited.stdout).title, 'Outer');
  await waitForFrameReady(browser.base, info => info.type === 'iframe' && info.url === 'https://signin.other.example/');
  const filled = await browser.script('fill.mjs', [], { AGENT_SIGN_IN: JSON.stringify({ host: 'signin.other.example', username: 'maya', password: PASSWORD }) });
  assert.deepEqual(JSON.parse(filled.stdout), { ok: true, filled: ['username', 'password'], url: 'https://signin.other.example/' });
});

// Stand-in X display and fake Chromium wrapper for cdp.mjs restart backoff:
// no fixed sleeps in the test or wrapper; a healthy run is pipe-chromium.mjs,
// which answers DevTools at once, until signaled by the test.
async function launcher(t, display) {
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-cdp-')) : await privateDir('omakase-cdp-');
  if (root) t.after(() => rm(dir, { recursive: true, force: true }));
  const starts = join(dir, 'starts'), mode = join(dir, 'mode'), healthyPid = join(dir, 'healthy.pid'), wrapper = join(dir, 'chromium');
  const home = join(dir, 'home');
  await mkdir(home);
  await writeFile(mode, 'crash');
  await writeFile(wrapper, `#!/bin/sh\necho "$(date +%s%3N)" >> '${starts}'\n` +
    `if [ "$(cat '${mode}')" = run ]; then\n  printf '%s\\n' "$$" > '${healthyPid}'\n  printf 'crash\\n' > '${mode}'\n` +
    `  : > '${join(home, 'boot')}'\n  exec '${process.execPath}' '${join(GUEST, '..', 'test', 'pipe-chromium.mjs')}'\nfi\nexit 1\n`, { mode: 0o755 });
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const cdp = spawnGroup(t, process.execPath, [join(GUEST, 'cdp.mjs'), '--port', '0', '--chromium', wrapper, '--no-sandbox',
    '--restart-ms', '100', '--healthy-ms', '300'], { ...(root ? { uid: 65534, gid: 65534 } : {}),
    env: { PATH: '/usr/bin:/bin', HOME: home, SPRITE_CDP_TOKEN: TOKEN, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile'), DISPLAY: display },
    stdio: ['ignore', 'pipe', 'pipe']
  });
  const launched = {
    said: '',
    run: () => writeFile(mode, 'run'),
    healthyPid: async () => Number((await readFile(healthyPid, 'utf8').catch(() => '')).trim()) || null,
    started: async () => (await readFile(starts, 'utf8').catch(() => '')).split('\n').filter(Boolean).map(Number)
  };
  cdp.stdout.on('data', chunk => { launched.said += chunk; });
  cdp.stderr.on('data', chunk => { launched.said += chunk; });
  return launched;
}

test('Chromium starts only once its display answers, backs off while it dies at once, and waits the first wait again after a healthy run', async t => {
  // A display on TCP 6000 + n alone (cdp.mjs displayAnswers), on a port the
  // kernel never hands out and no other test listens on (absent-port.mjs): one
  // found free and let go is anyone's, as tests in parallel take ports at once.
  const x = await absentPort('cdp.mjs display'), number = x - 6000;
  const launched = await launcher(t, `127.0.0.1:${number}`);
  const { started } = launched;
  const gaps = list => list.slice(1).map((at, i) => at - list[i]);

  // 1. No display: Chromium never starts while display waits (0.1 s doubling)
  // hit their cap of 32 * FIRST_WAIT_MS (3.2 s) twice without exceeding it.
  await waitFor(AbortSignal.timeout(30000), async () => {
    if ((await started()).length > 0) throw new Error(`Chromium started with no display to draw on. cdp.mjs said:\n${launched.said}`);
    return (launched.said.match(/does not answer.*trying again in 3\.2 s/g) ?? []).length >= 2;
  }, () => `the display's waits never reached 3.2 s twice. cdp.mjs said:\n${launched.said}`);
  assert.deepEqual(await started(), [], `Chromium started with no display to draw on. cdp.mjs said:\n${launched.said}`);
  assert.ok(!/trying again in 6\.4 s/.test(launched.said),
    `the display's waits did not stop at 3.2 s. cdp.mjs said:\n${launched.said}`);

  // 2. The display answers and Chromium crashes immediately: waits double from
  // 100 ms upward without tight-looping.
  const display = createTcpServer(socket => socket.destroy()).listen(x, '127.0.0.1');
  await once(display, 'listening');
  t.after(() => display.close());
  await waitFor(AbortSignal.timeout(20000), async () => (await started()).length >= 4,
    () => `fewer than 4 starts once the display answered. cdp.mjs said:\n${launched.said}`);
  const crashes = (await started()).slice(0, 4);
  for (const [i, gap] of gaps(crashes).entries()) {
    assert.ok(gap >= 100 * 2 ** i, `wait ${i + 1} was ${gap} ms, under ${100 * 2 ** i}: ${gaps(crashes)} ms. cdp.mjs said:\n${launched.said}`);
  }
  assert.match(launched.said, /Chromium closed soon after it started; trying again in 0\.1 s/);
  assert.match(launched.said, /Chromium closed soon after it started; trying again in 0\.2 s/);

  // 3. A run that answered DevTools and lasted past HEALTHY_MS (300 ms here)
  // resets Chromium's wait back to FIRST_WAIT_MS (100 ms), instead of
  // continuing the grown backoff.
  await launched.run();
  const pid = await waitFor(AbortSignal.timeout(20000), () => launched.healthyPid(),
    () => `healthy run never started. cdp.mjs said:\n${launched.said}`);
  await waitFor(AbortSignal.timeout(20000), () => /the browser answered/.test(launched.said),
    () => `healthy run never answered DevTools. cdp.mjs said:\n${launched.said}`);
  const beforeHealthy = await started();
  const healthyAt = beforeHealthy.at(-1);
  await waitFor(AbortSignal.timeout(5000), () => Date.now() - healthyAt >= 350,
    () => 'clock did not pass healthy threshold');
  const markBeforeStop = launched.said.length;
  try { process.kill(pid, 'SIGTERM'); } catch (error) { if (error.code !== 'ESRCH') throw error; }
  await waitFor(AbortSignal.timeout(20000), async () => (await started()).length >= beforeHealthy.length + 1,
    () => `no restart after healthy run. cdp.mjs said:\n${launched.said}`);
  await waitFor(AbortSignal.timeout(10000), () => /Chromium closed soon after it started/.test(launched.said.slice(markBeforeStop)),
    () => `post-healthy crash never logged reset wait. cdp.mjs said:\n${launched.said}`);
  assert.match(launched.said.slice(markBeforeStop), /Chromium closed soon after it started; trying again in 0\.1 s/,
    `healthy run did not reset Chromium wait to 0.1 s. cdp.mjs said:\n${launched.said}`);

  // 4. The display drops again: its wait starts over at 0.1 s, not 3.2 s.
  const markDisplayGone = launched.said.length;
  await new Promise(resolve => display.close(resolve));
  const gone = await waitFor(AbortSignal.timeout(20000), async () => launched.said.slice(markDisplayGone).match(/.*does not answer.*/)?.[0],
    () => `no "does not answer" once the display went. cdp.mjs said:\n${launched.said}`);
  assert.match(gone, /trying again in 0\.1 s/, `the display's wait did not start over. cdp.mjs said:\n${launched.said}`);
});

test('Chromium starts on a display that listens only on the abstract socket', { skip: process.platform !== 'linux' && 'abstract sockets are Linux\'s' }, async t => {
  let number;
  do number = 40000 + Math.floor(Math.random() * 20000); while (existsSync(`/tmp/.X11-unix/X${number}`));
  const display = createTcpServer(socket => socket.destroy()).listen(`\0/tmp/.X11-unix/X${number}`);
  await once(display, 'listening');
  t.after(() => display.close());
  const launched = await launcher(t, `:${number}`);
  await waitFor(AbortSignal.timeout(20000), async () => (await launched.started()).length >= 1,
    () => `Chromium never started on :${number}, which answers on the abstract socket. cdp.mjs said:\n${launched.said}`);
});
