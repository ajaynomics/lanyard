// agent/guest/cdp.mjs keeps the screen's browser to MAX_TABS pages: a visit
// opens a tab for each new site and leaves it, so a computer ran out of memory
// with 78 open. Past the cap, the oldest tabs a script opened close; the
// person's own tab and the one just opened never do. A stand-in Chromium on
// the pipe, so no browser is needed.
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync } from 'node:child_process';
import { mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { listenCdpPort, privateDir, spawnGroup } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

const BOUND_MS = 10_000;

const CDP = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest', 'cdp.mjs');
const TOKEN = 'ab'.repeat(32);

// Answers the few Target calls cdp.mjs makes, on fd 3 in and fd 4 out,
// starting with one tab of the person's.
const STAND_IN = `#!${process.execPath}
import { createReadStream, createWriteStream } from 'node:fs';
const out = createWriteStream('', { fd: 4 });
const pages = [{ targetId: 'person', type: 'page', url: 'about:blank', title: '', attached: false }];
let made = 0, targetChecks = 0, buffer = Buffer.alloc(0);
const answers = {
  'Browser.getVersion': () => ({ product: 'Stand-in', protocolVersion: '1.3', userAgent: 'stand-in' }),
  'Target.getTargets': () => { targetChecks++; return { targetInfos: [{ targetId: 'browser', type: 'browser' }, ...pages] }; },
  'Target.createTarget': ({ url }) => { const targetId = 'tab-' + String(++made).padStart(2, '0'); pages.push({ targetId, type: 'page', url, title: '', attached: false }); return { targetId }; },
  'Target.getTargetInfo': ({ targetId }) => ({ targetInfo: pages.find(page => page.targetId === targetId) }),
  'Target.attachToTarget': ({ targetId }) => { pages.find(page => page.targetId === targetId).attached = true; return { sessionId: 'session-' + targetId }; },
  'Target.closeTarget': ({ targetId }) => { const at = pages.findIndex(page => page.targetId === targetId); if (at >= 0) pages.splice(at, 1); return { success: at >= 0 }; },
  'Test.stats': () => ({ targetChecks })
};
createReadStream('', { fd: 3 }).on('data', chunk => {
  buffer = Buffer.concat([buffer, chunk]);
  for (let end = buffer.indexOf(0); end >= 0; end = buffer.indexOf(0)) {
    const { id, method, params } = JSON.parse(buffer.subarray(0, end).toString('utf8'));
    buffer = buffer.subarray(end + 1);
    out.write(JSON.stringify({ id, result: answers[method]?.(params ?? {}) ?? {} }) + '\\0');
  }
});
`;

async function browser(t) {
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-tab-cap-')) : await privateDir('omakase-tab-cap-');
  if (root) t.after(() => rm(dir, { recursive: true, force: true }));
  const chromium = join(dir, 'chromium');
  await writeFile(chromium, STAND_IN, { mode: 0o755 });
  await mkdir(join(dir, 'home'));
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const cdp = spawnGroup(t, process.execPath, [CDP, '--port', '0', '--chromium', chromium], { ...(root ? { uid: 65534, gid: 65534 } : {}),
    env: { PATH: '/usr/bin:/bin', HOME: join(dir, 'home'), SPRITE_CDP_TOKEN: TOKEN, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') },
    stdio: ['ignore', 'pipe', 'pipe'] });
  let said = '';
  cdp.stdout.on('data', chunk => { said += chunk; });
  cdp.stderr.on('data', chunk => { said += chunk; });
  const port = await listenCdpPort(cdp);
  const base = `http://127.0.0.1:${port}/${TOKEN}`;
  const pages = async () => (await (await fetch(`${base}/json/list`)).json()).filter(target => target.type === 'page').map(page => page.id);
  await waitFor(async () => {
    try {
      const response = await fetch(`${base}/json/list`);
      if (response.status === 200 && (await response.json()).some(target => target.type === 'page')) return true;
      if (response.status !== 503) throw new Error(`cdp.mjs /json/list returned ${response.status}: ${await response.text()}`);
    } catch (error) {
      if ((error.code ?? error.cause?.code) !== 'ECONNREFUSED') throw error;
    }
    return false;
  }, BOUND_MS, `cdp.mjs never listed a page`, 50);
  // A new tab as visit.mjs opens one: Target.createTarget on the browser's socket.
  const socket = new WebSocket(`ws://127.0.0.1:${port}/${TOKEN}/devtools/browser`);
  await waitFor(new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = () => reject(new Error(`refused; cdp.mjs said:\n${said}`)); }), BOUND_MS, 'cdp browser socket did not open');
  t.after(() => socket.close());
  let id = 0;
  const ask = (method, params) => waitFor(new Promise(resolve => {
    const asked = ++id;
    socket.addEventListener('message', function answered(event) {
      const message = JSON.parse(event.data);
      if (message.id === asked) { socket.removeEventListener('message', answered); resolve(message.result); }
    });
    socket.send(JSON.stringify({ id: asked, method, params }));
  }), BOUND_MS, `cdp ${method} did not answer`);
  const open = async url => (await ask('Target.createTarget', { url })).targetId;
  const attach = targetId => ask('Target.attachToTarget', { targetId, flatten: true });
  return { pages, open, attach, ask };
}

test('past MAX_TABS pages, the oldest tabs a script opened close; the person\'s tab and the newest stay', async t => {
  const { pages, open } = await browser(t);
  const opened = [];
  for (let i = 1; i <= 14; i++) opened.push(await open(`https://site-${i}.example/`));
  const left = await waitFor(async () => {
    const current = await pages();
    return current.length <= 12 && current;
  }, BOUND_MS, 'oldest tabs did not close to cap 12', 50);
  assert.equal(left.length, 12, `still open: ${left.join(' ')}`);
  assert.ok(left.includes('person'), 'the person\'s own tab was closed');
  assert.ok(left.includes(opened.at(-1)), 'the tab just opened was closed');
  assert.deepEqual(opened.filter(each => !left.includes(each)), opened.slice(0, 3), 'not the oldest three went');
});

test('a tab a script is attached to stays open past the cap; the next oldest go instead', async t => {
  const { pages, open, attach } = await browser(t);
  const opened = [await open('https://site-1.example/')];
  await attach(opened[0]);
  for (let i = 2; i <= 14; i++) opened.push(await open(`https://site-${i}.example/`));
  const left = await waitFor(async () => {
    const current = await pages();
    return current.length <= 12 && current;
  }, BOUND_MS, 'unattached tabs did not close to cap 12', 50);
  assert.equal(left.length, 12, `still open: ${left.join(' ')}`);
  assert.ok(left.includes(opened[0]), 'the attached tab was closed');
  assert.deepEqual(opened.filter(each => !left.includes(each)), opened.slice(1, 4), 'not the three oldest unattached tabs went');
});

test('under the cap, nothing closes', async t => {
  const { pages, open, ask } = await browser(t);
  const before = (await ask('Test.stats')).targetChecks;
  for (let i = 1; i <= 11; i++) await open(`https://site-${i}.example/`);
  await waitFor(async () => (await ask('Test.stats')).targetChecks >= before + 11, BOUND_MS, 'capTabs did not inspect all 11 tabs', 50);
  assert.equal((await pages()).length, 12);
});

test('cdp logs capTabs failures and malformed Chromium messages without leaking page text', async t => {
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-cdp-err-')) : await privateDir('omakase-cdp-err-');
  if (root) t.after(() => rm(dir, { recursive: true, force: true }));
  const chromium = join(dir, 'chromium');
  await writeFile(chromium, `#!${process.execPath}
import { createReadStream, createWriteStream } from 'node:fs';
const out = createWriteStream('', { fd: 4 });
const pages = [{ targetId: 'person', type: 'page', url: 'about:blank', title: '', attached: false }];
let buffer = Buffer.alloc(0);
createReadStream('', { fd: 3 }).on('data', chunk => {
  buffer = Buffer.concat([buffer, chunk]);
  for (let end = buffer.indexOf(0); end >= 0; end = buffer.indexOf(0)) {
    const { id, method } = JSON.parse(buffer.subarray(0, end).toString('utf8'));
    buffer = buffer.subarray(end + 1);
    if (method === 'Browser.getVersion') {
      out.write(JSON.stringify({ id, result: { product: 'Stand-in', protocolVersion: '1.3', userAgent: 'stand-in' } }) + '\\0');
    } else if (method === 'Target.createTarget') {
      out.write('secret-page-content-{bad-json\\0');
      out.write(JSON.stringify({ id, result: { targetId: 'tab-x' } }) + '\\0');
    } else if (method === 'Target.getTargets') {
      out.write(JSON.stringify({ id, error: { message: 'targets_boom' } }) + '\\0');
    } else {
      out.write(JSON.stringify({ id, result: { targetInfos: [{ targetId: 'browser', type: 'browser' }, ...pages] } }) + '\\0');
    }
  }
});
`, { mode: 0o755 });
  await mkdir(join(dir, 'home'));
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const cdp = spawnGroup(t, process.execPath, [CDP, '--port', '0', '--chromium', chromium], { ...(root ? { uid: 65534, gid: 65534 } : {}),
    env: { PATH: '/usr/bin:/bin', HOME: join(dir, 'home'), SPRITE_CDP_TOKEN: TOKEN, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') },
    stdio: ['ignore', 'pipe', 'pipe'] });
  const port = await listenCdpPort(cdp);
  let stderr = '';
  cdp.stderr.on('data', chunk => { stderr += chunk; });
  const base = `http://127.0.0.1:${port}/${TOKEN}`;
  await waitFor(async () => {
    const response = await fetch(`${base}/json/version`).catch(() => null);
    return response?.status === 200;
  }, 5000, 'cdp never became ready', 50);
  const socket = new WebSocket(`ws://127.0.0.1:${port}/${TOKEN}/devtools/browser`);
  await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
  t.after(() => socket.close());
  socket.send(JSON.stringify({ id: 1, method: 'Target.createTarget', params: { url: 'https://a.example/' } }));
  await waitFor(() => stderr.includes('cdp: capTabs failed:') && stderr.includes('cdp: failed to handle Chromium message:'),
    5000, () => `missing cdp logs in:\n${stderr}`, 50);
  assert.doesNotMatch(stderr, /secret-page-content/);
});

test('cdp logs Target.closeTarget and Target.detachFromTarget failures', async t => {
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-cdp-close-err-')) : await privateDir('omakase-cdp-close-err-');
  if (root) t.after(() => rm(dir, { recursive: true, force: true }));
  const chromium = join(dir, 'chromium');
  await writeFile(chromium, `#!${process.execPath}
import { createReadStream, createWriteStream } from 'node:fs';
const out = createWriteStream('', { fd: 4 });
const pages = [{ targetId: 'person', type: 'page', url: 'about:blank', title: '', attached: false }];
let made = 0, buffer = Buffer.alloc(0);
createReadStream('', { fd: 3 }).on('data', chunk => {
  buffer = Buffer.concat([buffer, chunk]);
  for (let end = buffer.indexOf(0); end >= 0; end = buffer.indexOf(0)) {
    const { id, method, params } = JSON.parse(buffer.subarray(0, end).toString('utf8'));
    buffer = buffer.subarray(end + 1);
    if (method === 'Browser.getVersion') {
      out.write(JSON.stringify({ id, result: { product: 'Stand-in', protocolVersion: '1.3', userAgent: 'stand-in' } }) + '\\0');
    } else if (method === 'Target.createTarget') {
      const targetId = 'tab-' + String(++made).padStart(2, '0');
      pages.push({ targetId, type: 'page', url: params.url, title: '', attached: false });
      out.write(JSON.stringify({ id, result: { targetId } }) + '\\0');
    } else if (method === 'Target.getTargetInfo') {
      out.write(JSON.stringify({ id, result: { targetInfo: pages.find(p => p.targetId === params.targetId) } }) + '\\0');
    } else if (method === 'Target.getTargets') {
      out.write(JSON.stringify({ id, result: { targetInfos: [{ targetId: 'browser', type: 'browser' }, ...pages] } }) + '\\0');
    } else if (method === 'Target.attachToTarget') {
      out.write(JSON.stringify({ id, result: { sessionId: 'sess-' + params.targetId } }) + '\\0');
    } else if (method === 'Target.closeTarget') {
      out.write(JSON.stringify({ id, error: { message: 'close_target_boom' } }) + '\\0');
    } else if (method === 'Target.detachFromTarget') {
      out.write(JSON.stringify({ id, error: { message: 'detach_boom' } }) + '\\0');
    } else {
      out.write(JSON.stringify({ id, result: {} }) + '\\0');
    }
  }
});
`, { mode: 0o755 });
  await mkdir(join(dir, 'home'));
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const cdp = spawnGroup(t, process.execPath, [CDP, '--port', '0', '--chromium', chromium], { ...(root ? { uid: 65534, gid: 65534 } : {}),
    env: { PATH: '/usr/bin:/bin', HOME: join(dir, 'home'), SPRITE_CDP_TOKEN: TOKEN, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') },
    stdio: ['ignore', 'pipe', 'pipe'] });
  const port = await listenCdpPort(cdp);
  let stderr = '';
  cdp.stderr.on('data', chunk => { stderr += chunk; });
  const base = `http://127.0.0.1:${port}/${TOKEN}`;
  await waitFor(async () => (await fetch(`${base}/json/version`).catch(() => null))?.status === 200,
    5000, 'cdp never became ready', 50);

  const browserWs = new WebSocket(`ws://127.0.0.1:${port}/${TOKEN}/devtools/browser`);
  await new Promise((resolve, reject) => { browserWs.onopen = resolve; browserWs.onerror = reject; });
  t.after(() => browserWs.close());
  for (let i = 1; i <= 12; i++) browserWs.send(JSON.stringify({ id: i, method: 'Target.createTarget', params: { url: `https://s${i}.example/` } }));

  const pageWs = new WebSocket(`ws://127.0.0.1:${port}/${TOKEN}/devtools/page/person`);
  await new Promise((resolve, reject) => { pageWs.onopen = resolve; pageWs.onerror = reject; });
  pageWs.close();

  await waitFor(() => stderr.includes('cdp: Target.closeTarget failed') && stderr.includes('cdp: Target.detachFromTarget failed'),
    5000, () => `missing close/detach failure logs in:\n${stderr}`, 50);
  assert.match(stderr, /close_target_boom/);
  assert.match(stderr, /detach_boom/);
});

test('waitFor rejects loudly at its bound when a promise never signals', async () => {
  await assert.rejects(waitFor(new Promise(() => {}), 10, 'stuck tab-cap latch'), /stuck tab-cap latch after 0\.01s/);
});
