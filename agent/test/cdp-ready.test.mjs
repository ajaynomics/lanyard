// cdp.mjs holds DevTools' port from boot, while Chromium on its pipe takes
// seconds to answer, and longer after a restart. Until Chromium has answered,
// it says the browser is not running (503), to anyone, at once: never a 404
// a readiness probe takes for a browser that is up (sprites-bridge.mjs
// screenUp), and never a call left waiting on a browser that is not there.
// Chromium here is a stand-in on the real pipe (pipe-chromium.mjs).
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { createServer as createTcpServer, connect } from 'node:net';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { listenCdpPort, privateDir, spawnGroup } from './processes.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const TOKEN = 'b'.repeat(64);

// Its stdout, line by line, waited on: cdp.mjs says when it listens and when its browser answered.
function lines(stream) {
  let text = '';
  const waiting = [];
  const has = (line, count) => text.split(line).length - 1 >= count;
  stream.setEncoding('utf8').on('data', chunk => {
    text += chunk;
    for (const each of [...waiting]) if (has(each.line, each.count)) { waiting.splice(waiting.indexOf(each), 1); each.resolve(); }
  });
  return { said: () => text, heard: (line, count = 1) => has(line, count) ? Promise.resolve() : new Promise(resolve => waiting.push({ line, count, resolve })) };
}

test('until its browser has answered, and after it crashes until it answers again, DevTools says it is not running, to anyone, at once', async t => {
  // cdp.mjs refuses root, as a Sprite never runs it so; as root (CI), it runs as nobody.
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-cdp-ready-')) : await privateDir('omakase-cdp-ready-');
  if (root) t.after(() => rm(dir, { recursive: true, force: true }));
  const home = join(dir, 'home');
  await mkdir(home);
  const chromium = join(dir, 'chromium');
  await writeFile(chromium, `#!/bin/sh\nexec '${process.execPath}' '${join(HERE, 'pipe-chromium.mjs')}' "$@"\n`, { mode: 0o755 });
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const cdp = spawnGroup(t, process.execPath, [join(HERE, '..', 'guest', 'cdp.mjs'), '--port', '0', '--chromium', chromium], { ...(root ? { uid: 65534, gid: 65534 } : {}),
    env: { PATH: '/usr/bin:/bin', HOME: home, SPRITE_CDP_TOKEN: TOKEN, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') }, stdio: ['ignore', 'pipe', 'pipe'] });
  const out = lines(cdp.stdout), err = lines(cdp.stderr);
  const port = await listenCdpPort(cdp);
  const ask = async path => {
    const response = await fetch(`http://127.0.0.1:${port}${path}`, { signal: AbortSignal.timeout(5000) });
    return [response.status, await response.text()];
  };
  const upgradeHead = path => new Promise((resolve, reject) => {
    const socket = connect(port, '127.0.0.1', () => socket.write(
      `GET ${path} HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n` +
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'));
    let got = '';
    const done = () => { socket.destroy(); resolve(got.split('\r\n')[0]); };
    socket.on('data', chunk => { got += String(chunk); if (got.includes('\r\n\r\n')) done(); });
    socket.on('close', done);
    socket.on('error', reject);
  });

  assert.deepEqual(await ask('/json/version'), [503, 'the browser is not running'], 'without its token');
  assert.deepEqual(await ask(`/${TOKEN}/json/version`), [503, 'the browser is not running'], 'with it, answered at once');
  assert.match(await upgradeHead(`/${TOKEN}/devtools/browser`), /^HTTP\/1\.1 503 /, 'browser upgrade refused with 503 before Chromium answers');

  await writeFile(join(home, 'boot'), '');
  await out.heard('cdp: the browser answered');
  assert.deepEqual(await ask('/json/version'), [404, 'Not found'], 'without its token, nothing');
  const [status, body] = await ask(`/${TOKEN}/json/version`);
  assert.equal(status, 200, out.said());
  assert.equal(JSON.parse(body).Browser, 'PipeChromium/1.0');
  assert.match(await upgradeHead(`/${TOKEN}/devtools/browser`), /^HTTP\/1\.1 101 /, 'browser upgrade succeeds once Chromium answered');

  // Its Chromium crashes; cdp.mjs starts it again, cold.
  await writeFile(join(home, 'crash'), '');
  await err.heard('pipe-chromium: started', 2);
  assert.deepEqual(await ask(`/${TOKEN}/json/version`), [503, 'the browser is not running'], 'not up again until it answers again');
  assert.deepEqual(await ask('/json/version'), [503, 'the browser is not running']);
  assert.match(await upgradeHead(`/${TOKEN}/devtools/browser`), /^HTTP\/1\.1 503 /, 'browser upgrade refused with 503 while replacement Chromium boots');
  await writeFile(join(home, 'boot'), '');
  await out.heard('cdp: the browser answered', 2);
  assert.equal((await ask(`/${TOKEN}/json/version`))[0], 200, out.said());
  assert.match(await upgradeHead(`/${TOKEN}/devtools/browser`), /^HTTP\/1\.1 101 /, 'browser upgrade succeeds once replacement Chromium answered');
});

test('pipe-chromium honors a crash marker present before its watcher registers, instead of answering DevTools', async t => {
  const home = await privateDir('omakase-pipe-chromium-crash-');
  await writeFile(join(home, 'boot'), '');
  await writeFile(join(home, 'crash'), '');
  const child = spawnGroup(t, process.execPath, [join(HERE, 'pipe-chromium.mjs')], {
    env: { PATH: '/usr/bin:/bin', HOME: home },
    stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe']
  });
  let reply = '', stderr = '';
  child.stderr.setEncoding('utf8').on('data', chunk => { stderr += chunk; });
  const answered = new Promise(resolve => {
    child.stdio[4].setEncoding('utf8').on('data', chunk => {
      reply += chunk;
      if (reply.includes('\0')) resolve({ kind: 'reply', reply });
    });
  });
  const exited = new Promise(resolve => child.once('exit', (code, signal) => resolve({ kind: 'exit', code, signal })));
  child.stdio[3].on('error', () => {});
  child.stdio[3].write(`${JSON.stringify({ id: 1, method: 'Browser.getVersion' })}\0`);
  const outcome = await Promise.race([answered, exited]);
  assert.deepEqual(outcome, { kind: 'exit', code: 1, signal: null }, 'a pre-existing crash marker exits 1 instead of answering DevTools');
  assert.equal(stderr, '', 'does not announce started before its crash watcher and check run');
  assert.equal(existsSync(join(home, 'crash')), false, 'crash marker cleaned up');
  assert.equal(existsSync(join(home, 'boot')), false, 'boot marker cleaned up');
});

test('cdp.mjs fails with EADDRINUSE when its --port is already held', async t => {
  const blocker = createTcpServer();
  await new Promise(resolve => blocker.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => blocker.close(resolve)));
  const taken = blocker.address().port;
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-cdp-taken-')) : await privateDir('omakase-cdp-taken-');
  if (root) t.after(() => rm(dir, { recursive: true, force: true }));
  const home = join(dir, 'home');
  await mkdir(home);
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const cdp = spawnGroup(t, process.execPath, [join(HERE, '..', 'guest', 'cdp.mjs'), '--port', String(taken), '--chromium', '/bin/false'], { ...(root ? { uid: 65534, gid: 65534 } : {}),
    env: { PATH: '/usr/bin:/bin', HOME: home, SPRITE_CDP_TOKEN: TOKEN, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') }, stdio: ['ignore', 'pipe', 'pipe'] });
  let stderr = '';
  cdp.stderr.setEncoding('utf8').on('data', chunk => { stderr += chunk; });
  const [code] = await new Promise(resolve => cdp.once('exit', (c, s) => resolve([c, s])));
  assert.notEqual(code, 0);
  assert.match(stderr, /EADDRINUSE/);
});

test('--port 0 binds an ephemeral port and serves matching webSocketDebuggerUrl values', async t => {
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-cdp-port0-')) : await privateDir('omakase-cdp-port0-');
  if (root) t.after(() => rm(dir, { recursive: true, force: true }));
  const home = join(dir, 'home');
  await mkdir(home);
  const chromium = join(dir, 'chromium');
  await writeFile(chromium, `#!/bin/sh\nexec '${process.execPath}' '${join(HERE, 'pipe-chromium.mjs')}' "$@"\n`, { mode: 0o755 });
  await writeFile(join(home, 'boot'), '');
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const cdp = spawnGroup(t, process.execPath, [join(HERE, '..', 'guest', 'cdp.mjs'), '--port', '0', '--chromium', chromium], { ...(root ? { uid: 65534, gid: 65534 } : {}),
    env: { PATH: '/usr/bin:/bin', HOME: home, SPRITE_CDP_TOKEN: TOKEN, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') }, stdio: ['ignore', 'pipe', 'pipe'] });
  let stderr = '';
  cdp.stderr.setEncoding('utf8').on('data', chunk => { stderr += chunk; });
  const out = lines(cdp.stdout);
  const port = await listenCdpPort(cdp);
  assert.ok(port > 0 && port !== 9222, `expected ephemeral bound port, got ${port}\n${stderr}`);
  await out.heard('cdp: the browser answered');
  const versionRes = await fetch(`http://127.0.0.1:${port}/${TOKEN}/json/version`, { signal: AbortSignal.timeout(5000) });
  assert.equal(versionRes.status, 200);
  const version = await versionRes.json();
  assert.equal(version.webSocketDebuggerUrl, `ws://127.0.0.1:${port}/${TOKEN}/devtools/browser`);
  const listRes = await fetch(`http://127.0.0.1:${port}/${TOKEN}/json/list`, { signal: AbortSignal.timeout(5000) });
  assert.equal(listRes.status, 200);
  assert.deepEqual(await listRes.json(), []);
  const socket = new WebSocket(version.webSocketDebuggerUrl);
  t.after(() => socket.close());
  await new Promise((resolve, reject) => {
    socket.addEventListener('open', resolve, { once: true });
    socket.addEventListener('error', () => reject(new Error('WebSocket failed')), { once: true });
  });
});
