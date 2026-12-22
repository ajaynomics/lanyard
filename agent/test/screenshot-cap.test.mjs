// Desktop screenshots (agent/guest/server.js + agent/desktop.mjs) and the
// headless visit_website fallback (agent/browser.mjs) share visit.mjs's
// SHOT_LIMIT JPEG step-down helper (agent/guest/screenshot.mjs), keeping every
// screenshot bounded while still delivering an image block to the model.
import assert from 'node:assert/strict';
import test from 'node:test';
import { createServer } from 'node:http';
import { chmod, mkdir, readFile, readdir, writeFile } from 'node:fs/promises';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { deflateSync, crc32 } from 'node:zlib';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { realBackend, buildHandler } from '../guest/server.js';
import { desktop } from '../desktop.mjs';
import { visitWebsite } from '../browser.mjs';
import { createRuntime } from '../runtime.mjs';
import { tuneSpritesBridges } from '../computers.mjs';
import { spritesStandIn } from './sprites-stand-in.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';

const AGENT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SHOT_LIMIT = 40_000;
const JPEG_MAGIC = Buffer.from([0xff, 0xd8, 0xff]);
const scope = { actorId: 'alice', workspaceId: 'one' };

// A real high-detail 1280x800 PNG (~1.1 MB raw -> ~1.46 MB base64), well over SHOT_LIMIT.
function bigPng(width = 1280, height = 800) {
  const rowSize = 1 + width * 3;
  const raw = Buffer.alloc(rowSize * height);
  let state = 0x12345678;
  const next = () => { state = (Math.imul(state, 1664525) + 1013904223) >>> 0; return state; };
  for (let y = 0; y < height; y++) {
    const off = y * rowSize;
    raw[off] = 0;
    for (let x = 0; x < width; x++) {
      const p = off + 1 + x * 3;
      if (y >= 80 && y < 440 && x >= 100 && x < 800) {
        const n = next();
        raw[p] = ((x * 255 / 800) ^ (n & 31)) & 255;
        raw[p + 1] = ((y * 255 / 440) ^ ((n >>> 8) & 31)) & 255;
        raw[p + 2] = (((x + y) & 255) ^ ((n >>> 16) & 31)) & 255;
      } else {
        raw[p] = 245; raw[p + 1] = 247; raw[p + 2] = 250;
      }
    }
  }
  const chunk = (type, data) => {
    const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
    const len = Buffer.alloc(4); len.writeUInt32BE(data.length, 0);
    const sum = Buffer.alloc(4); sum.writeUInt32BE(crc32(body) >>> 0, 0);
    return Buffer.concat([len, body, sum]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0); ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; ihdr[9] = 2;
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', ihdr),
    chunk('IDAT', deflateSync(raw)),
    chunk('IEND', Buffer.alloc(0))
  ]);
}

// A fake `scrot` binary on PATH that mimics scrot 2.0.0: records every call,
// writes an oversized JPEG at high quality/scale, and fits under SHOT_LIMIT
// once stepped down to quality <= 45 and -t <= 60 (writing `<base>-thumb.jpg`).
async function fakeScrot(dir) {
  const bin = join(dir, 'bin');
  const log = join(dir, 'scrot.log');
  await mkdir(bin, { recursive: true });
  const script = `#!${process.execPath}
import { appendFileSync, writeFileSync } from 'node:fs';
const args = process.argv.slice(2);
appendFileSync(${JSON.stringify(log)}, JSON.stringify(args) + '\\n');
let quality = null, thumb = null, out = null;
for (let i = 0; i < args.length; i++) {
  if (args[i] === '-q') quality = Number(args[++i]);
  else if (args[i] === '-t') thumb = Number(args[++i]);
  else if (!args[i].startsWith('-')) out = args[i];
}
const jpeg = size => {
  const buf = Buffer.alloc(size, 0x42);
  buf[0] = 0xff; buf[1] = 0xd8; buf[2] = 0xff; buf[3] = 0xe0;
  buf[size - 2] = 0xff; buf[size - 1] = 0xd9;
  return buf;
};
if (quality === null) {
  // Old PNG capture path: 90 KB PNG (120 KB base64), well above SHOT_LIMIT.
  const png = Buffer.alloc(90000, 0x11);
  Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(png);
  writeFileSync(out, png);
} else {
  const fullSize = quality >= 80 ? 90000 : 45000;
  writeFileSync(out, jpeg(fullSize));
  if (thumb !== null) {
    const thumbPath = out.replace(/(\\.[^.]+)$/, '-thumb$1');
    const thumbSize = thumb >= 75 ? 45000 : 18000;
    writeFileSync(thumbPath, jpeg(thumbSize));
  }
}
`;
  const scrot = join(bin, 'scrot');
  await writeFile(scrot, script);
  await chmod(scrot, 0o755);
  return { bin, log };
}

test('desktop capture steps down JPEG quality and scale in server.js to fit SHOT_LIMIT and desktop forwards image/jpeg', async () => {
  const dir = await privateDir('omakase-shot-desk-');
  const tmp = join(dir, 'tmp');
  await mkdir(tmp, { recursive: true });
  const { bin, log } = await fakeScrot(dir);
  const backend = realBackend({ ...process.env, PATH: `${bin}:${process.env.PATH}`, TMPDIR: tmp });

  const shot = await backend.capture();
  const bytes = shot.bytes ?? shot.png;
  const b64 = bytes.toString('base64');
  assert.equal(shot.mime, 'image/jpeg');
  assert.ok(b64.length > 0 && b64.length <= SHOT_LIMIT, `expected <= ${SHOT_LIMIT} b64 chars, got ${b64.length}`);
  assert.deepEqual(bytes.subarray(0, 3), JPEG_MAGIC);

  const calls = (await readFile(log, 'utf8')).trim().split('\n').map(line => JSON.parse(line));
  assert.equal(calls.length, 3, 'should stop on the first rung that fits SHOT_LIMIT');
  assert.ok(calls[0].includes('-q') && calls[0][calls[0].indexOf('-q') + 1] === '80');
  assert.ok(calls[1].includes('-t') && calls[1][calls[1].indexOf('-t') + 1] === '75');
  assert.ok(calls[2].includes('-t') && calls[2][calls[2].indexOf('-t') + 1] === '60');
  assert.deepEqual(await readdir(tmp), [], 'temp screenshot and thumbnail files are cleaned up');

  // desktop tool honors reply.mime = image/jpeg
  const env = {
    id: 'sprites:ss-shot-c1',
    onDesk: async () => JSON.stringify({ ok: true, result: 'captured', width: 1280, height: 800, mime: shot.mime, image_b64: b64 })
  };
  const result = await desktop.execute({ action: 'screenshot' }, { env }, ctx);
  assert.deepEqual(result.output[1], { type: 'image', data: b64, mimeType: 'image/jpeg' });
});

test('headless visit_website fallback caps an oversized 1280x800 PNG to a bounded JPEG within SHOT_LIMIT', async () => {
  const oversized = bigPng();
  assert.ok(oversized.toString('base64').length > SHOT_LIMIT * 10, 'fixture must be well over SHOT_LIMIT');
  const env = {
    cwd: '/computer/1',
    createDir: async () => ({ ok: true }),
    exec: async (command, options) => {
      if (command.includes('--dump-dom')) options.onOutput('<title>Big Page</title><p>Hello</p>', ctx, { stream: 'stdout' });
      return { ok: true, value: { exitCode: 0 } };
    },
    readBinaryFile: async () => ({ ok: true, value: new Uint8Array(oversized) })
  };
  const result = await visitWebsite.execute({ url: 'https://example.test/' }, { env }, ctx);
  const image = result.output.find(block => block.type === 'image');
  assert.ok(image, 'model must still receive an image block');
  assert.equal(image.mimeType, 'image/jpeg');
  assert.ok(image.data.length > 0 && image.data.length <= SHOT_LIMIT, `expected <= ${SHOT_LIMIT} b64 chars, got ${image.data.length}`);
  assert.deepEqual(Buffer.from(image.data, 'base64').subarray(0, 3), JPEG_MAGIC);

  // Oversized undecodable bytes must never leak past SHOT_LIMIT.
  const garbageEnv = { ...env, readBinaryFile: async () => ({ ok: true, value: new Uint8Array(60_000) }) };
  const garbageResult = await visitWebsite.execute({ url: 'https://example.test/' }, { env: garbageEnv }, ctx);
  assert.equal(garbageResult.output.find(block => block.type === 'image'), undefined);
});

test('visit.mjs, server.js and browser.mjs share the single screenshot.mjs step-down helper', async () => {
  const helper = await import('../guest/screenshot.mjs');
  assert.equal(helper.SHOT_LIMIT, SHOT_LIMIT);
  assert.equal(helper.SHOT_TRIES.length, 5);

  const tried = [];
  const fitted = await helper.boundedScreenshot(async step => {
    tried.push(step);
    return step.scale <= 0.6 ? 'A'.repeat(1000) : 'A'.repeat(SHOT_LIMIT + 1);
  });
  assert.equal(fitted.length, 1000);
  assert.equal(tried.length, 3);

  const none = await helper.boundedScreenshot(async () => 'A'.repeat(SHOT_LIMIT + 1));
  assert.equal(none, '');

  const visitSrc = await readFile(join(AGENT, 'guest/visit.mjs'), 'utf8');
  const serverSrc = await readFile(join(AGENT, 'guest/server.js'), 'utf8');
  const browserSrc = await readFile(join(AGENT, 'browser.mjs'), 'utf8');
  assert.match(visitSrc, /from '\.\/screenshot\.mjs'/);
  assert.match(serverSrc, /from "\.\/screenshot\.mjs"/);
  assert.match(browserSrc, /from '\.\/guest\/screenshot\.mjs'/);
  assert.doesNotMatch(visitSrc, /const SHOT_LIMIT\s*=/);
  assert.doesNotMatch(visitSrc, /const SHOT_TRIES\s*=/);
});

test('the model still receives a bounded JPEG image block from a desktop screenshot through the full runtime', async t => {
  const dir = await privateDir('omakase-shot-e2e-');
  const { bin } = await fakeScrot(dir);
  const bearer = 'e'.repeat(64);
  const real = realBackend({ ...process.env, PATH: `${bin}:${process.env.PATH}` });
  const desk = createServer(buildHandler({
    token: bearer,
    backend: { ...real, geometry: async () => '1280 800', browserWindow: async () => true, run: async () => ({ stdout: '', stderr: '' }) }
  }));
  await new Promise(resolve => desk.listen(0, '127.0.0.1', resolve));
  const devtools = createServer((_req, res) => res.writeHead(404).end());
  await new Promise(resolve => devtools.listen(0, '127.0.0.1', resolve));
  const api = await spritesStandIn(dir, { guestEnv: { PI_DESKTOP_TOKEN: bearer }, relayArgs: ['--desk-port', String(desk.address().port)] });
  const saved = { SPRITES_URL: process.env.SPRITES_URL, SPRITES_TOKEN: process.env.SPRITES_TOKEN, SPRITES_IMAGE: process.env.SPRITES_IMAGE };
  Object.assign(process.env, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const untune = tuneSpritesBridges({ cdpPort: devtools.address().port });
  t.after(async () => {
    untune();
    for (const [k, v] of Object.entries(saved)) if (v === undefined) delete process.env[k]; else process.env[k] = v;
    await api.close();
    await new Promise(resolve => { desk.close(resolve); desk.closeAllConnections?.(); });
    await new Promise(resolve => { devtools.close(resolve); devtools.closeAllConnections?.(); });
  });

  let modelSaw;
  const provider = scriptedProvider([
    message(call('desktop', { action: 'screenshot' }, { id: 'toolu_desk_1' }), { stopReason: 'toolUse' }),
    context => { modelSaw = context.messages.at(-1); return message('I see the screen.'); }
  ]);
  const runtime = await createRuntime({ storePath: join(dir, 'state.sqlite'), execution: 'trusted-local-single-tenant', sprites: { token: api.token, image: api.image } }, {
    ...provider, authorize: async requested => ({ ...requested, allowed: true, cwd: dir }), invoke: railsStandIn().invoke, onComputerLog: () => {}
  });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sub = await runtime.submit(id, { ...scope, requestId: 'go', content: 'Look at the screen', definition: definition({ computer: { provider: 'sprites', name: 'ss-shot-e2e' } }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');

  assert.equal(modelSaw?.role, 'toolResult');
  const image = modelSaw.content.find(block => block.type === 'image');
  assert.ok(image, 'model must receive an image block');
  assert.equal(image.mimeType, 'image/jpeg');
  assert.ok(image.data.length > 0 && image.data.length <= SHOT_LIMIT, `expected <= ${SHOT_LIMIT} b64 chars, got ${image.data.length}`);
  assert.deepEqual(Buffer.from(image.data, 'base64').subarray(0, 3), JPEG_MAGIC);
});

test('desktop capture fails loudly instead of returning captured with no image when every rung exceeds SHOT_LIMIT', async t => {
  const dir = await privateDir('omakase-shot-oversize-');
  const bin = join(dir, 'bin');
  const tmp = join(dir, 'tmp');
  await mkdir(bin, { recursive: true });
  await mkdir(tmp, { recursive: true });
  // Fake scrot that always writes an oversized JPEG (> SHOT_LIMIT in base64) at every quality and scale.
  const oversizeScript = `#!${process.execPath}
import { writeFileSync } from 'node:fs';
const args = process.argv.slice(2);
let thumb = null, out = null;
for (let i = 0; i < args.length; i++) {
  if (args[i] === '-t') thumb = Number(args[++i]);
  else if (!args[i].startsWith('-') && args[i - 1] !== '-q') out = args[i];
}
const jpeg = Buffer.alloc(50000, 0x42);
jpeg[0] = 0xff; jpeg[1] = 0xd8; jpeg[2] = 0xff; jpeg[3] = 0xe0;
jpeg[jpeg.length - 2] = 0xff; jpeg[jpeg.length - 1] = 0xd9;
writeFileSync(out, jpeg);
if (thumb !== null) writeFileSync(out.replace(/(\\.[^.]+)$/, '-thumb$1'), jpeg);
`;
  const scrot = join(bin, 'scrot');
  await writeFile(scrot, oversizeScript);
  await chmod(scrot, 0o755);

  const backend = realBackend({ ...process.env, PATH: `${bin}:${process.env.PATH}`, TMPDIR: tmp });
  await assert.rejects(() => backend.capture(), /screenshot exceeded size limit/);
  assert.deepEqual(await readdir(tmp), [], 'temp files cleaned up after size-limit failure');

  const bearer = 'f'.repeat(64);
  const server = createServer(buildHandler({
    token: bearer,
    backend: { ...backend, geometry: async () => '1280 800', browserWindow: async () => true, run: async () => ({ stdout: '', stderr: '' }) }
  }));
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); }));

  const response = await fetch(`http://127.0.0.1:${server.address().port}/action`, {
    method: 'POST',
    headers: { authorization: `Bearer ${bearer}`, 'content-type': 'application/json' },
    body: JSON.stringify({ action: 'screenshot' })
  });
  const body = await response.json();
  assert.equal(response.status, 500, 'HTTP action must fail, not return 200 captured with no image');
  assert.equal(body.ok, false);
  assert.match(body.error, /screenshot exceeded size limit/);
  assert.equal(body.image_b64, undefined);
});
