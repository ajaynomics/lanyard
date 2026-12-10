// agent/guest/cdp.mjs keeps the screen's browser to MAX_TABS pages: a visit
// opens a tab for each new site and leaves it, so a computer ran out of memory
// with 78 open. Past the cap, the oldest tabs a script opened close; the
// person's own tab and the one just opened never do. A stand-in Chromium on
// the pipe, so no browser is needed.
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync } from 'node:child_process';
import { mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { setTimeout as pause } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { privateDir, spawnGroup } from './processes.mjs';

const CDP = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest', 'cdp.mjs');
const TOKEN = 'ab'.repeat(32);
const freePort = () => new Promise(resolve => { const server = createServer().listen(0, '127.0.0.1', () => { const { port } = server.address(); server.close(() => resolve(port)); }); });

// Answers the few Target calls cdp.mjs makes, on fd 3 in and fd 4 out,
// starting with one tab of the person's.
const STAND_IN = `#!${process.execPath}
import { createReadStream, createWriteStream } from 'node:fs';
const out = createWriteStream('', { fd: 4 });
const pages = [{ targetId: 'person', type: 'page', url: 'about:blank', title: '', attached: false }];
let made = 0, buffer = Buffer.alloc(0);
const answers = {
  'Browser.getVersion': () => ({ product: 'Stand-in', protocolVersion: '1.3', userAgent: 'stand-in' }),
  'Target.getTargets': () => ({ targetInfos: [{ targetId: 'browser', type: 'browser' }, ...pages] }),
  'Target.createTarget': ({ url }) => { const targetId = 'tab-' + String(++made).padStart(2, '0'); pages.push({ targetId, type: 'page', url, title: '', attached: false }); return { targetId }; },
  'Target.getTargetInfo': ({ targetId }) => ({ targetInfo: pages.find(page => page.targetId === targetId) }),
  'Target.attachToTarget': ({ targetId }) => { pages.find(page => page.targetId === targetId).attached = true; return { sessionId: 'session-' + targetId }; },
  'Target.closeTarget': ({ targetId }) => { const at = pages.findIndex(page => page.targetId === targetId); if (at >= 0) pages.splice(at, 1); return { success: at >= 0 }; }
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
  const port = await freePort();
  const cdp = spawnGroup(t, process.execPath, [CDP], { ...(root ? { uid: 65534, gid: 65534 } : {}),
    env: { PATH: '/usr/bin:/bin', HOME: join(dir, 'home'), SPRITE_CDP_TOKEN: TOKEN, SPRITE_CDP_PORT: String(port),
      SPRITE_CHROMIUM: chromium, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') },
    stdio: ['ignore', 'pipe', 'pipe'] });
  let said = '';
  cdp.stdout.on('data', chunk => { said += chunk; });
  cdp.stderr.on('data', chunk => { said += chunk; });
  const base = `http://127.0.0.1:${port}/${TOKEN}`;
  const pages = async () => (await (await fetch(`${base}/json/list`)).json()).filter(target => target.type === 'page').map(page => page.id);
  for (let tries = 0; ; tries++) {
    try { if ((await pages()).length) break; } catch {}
    if (tries > 100) throw new Error(`cdp.mjs never listed a page; it said:\n${said}`);
    await pause(100);
  }
  // A new tab as visit.mjs opens one: Target.createTarget on the browser's socket.
  const socket = new WebSocket(`ws://127.0.0.1:${port}/${TOKEN}/devtools/browser`);
  await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = () => reject(new Error(`refused; cdp.mjs said:\n${said}`)); });
  t.after(() => socket.close());
  let id = 0;
  const ask = (method, params) => new Promise(resolve => {
    const asked = ++id;
    socket.addEventListener('message', function answered(event) {
      const message = JSON.parse(event.data);
      if (message.id === asked) { socket.removeEventListener('message', answered); resolve(message.result); }
    });
    socket.send(JSON.stringify({ id: asked, method, params }));
  });
  const open = async url => (await ask('Target.createTarget', { url })).targetId;
  const attach = targetId => ask('Target.attachToTarget', { targetId, flatten: true });
  return { pages, open, attach };
}

test('past MAX_TABS pages, the oldest tabs a script opened close; the person\'s tab and the newest stay', async t => {
  const { pages, open } = await browser(t);
  const opened = [];
  for (let i = 1; i <= 14; i++) opened.push(await open(`https://site-${i}.example/`));
  let left;
  for (let tries = 0; tries < 50; tries++) {
    left = await pages();
    if (left.length <= 12) break;
    await pause(100);
  }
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
  let left;
  for (let tries = 0; tries < 50; tries++) {
    left = await pages();
    if (left.length <= 12) break;
    await pause(100);
  }
  assert.equal(left.length, 12, `still open: ${left.join(' ')}`);
  assert.ok(left.includes(opened[0]), 'the attached tab was closed');
  assert.deepEqual(opened.filter(each => !left.includes(each)), opened.slice(1, 4), 'not the three oldest unattached tabs went');
});

test('under the cap, nothing closes', async t => {
  const { pages, open } = await browser(t);
  for (let i = 1; i <= 11; i++) await open(`https://site-${i}.example/`);
  await pause(300);
  assert.equal((await pages()).length, 12);
});
