// A Sprite stopped while idle is woken by the first screen call, and its
// relay answers seconds before the screen's browser does: before DevTools
// listens, a visit found no browser and a desktop capture took a black frame.
// After a wake the bridge waits, once and within a bound, for DevTools to
// answer, as cdp.mjs does to anyone without its token: 404.
import assert from 'node:assert/strict';
import test from 'node:test';
import { existsSync } from 'node:fs';
import { chmod, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { createServer as createTcpServer, connect } from 'node:net';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { wakeSprite, screenScript, deskAction, tuneSpritesBridges } from '../computers.mjs';
import { retainedVisit } from '../browser.mjs';
import { retainedDesktop } from '../desktop.mjs';
import { spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { BOUND_MS, waitFor } from './wait-for.mjs';

const listen = server => new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const close = server => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); });

function setEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

// A retained screen's Sprite, made and then stopped as the platform stops one
// while idle; its DevTools answers only when told to.
async function stoppedScreen(t, name, { waitMs = 15000, spawnerEnv = {}, visitExit = 0, running = false } = {}) {
  const root = await privateDir('omakase-screen-wake-');
  const script = join(root, 'visit.mjs');
  await writeFile(script, visitExit ? `process.exit(${visitExit});\n` :
    'process.stdout.write(JSON.stringify({ title: "Example", text: "Hello", screenshot: "AAAA" }) + "\\n");\n');
  // Retain the kernel-assigned port; closing and rebinding lets another test take it.
  let ready = false, probes = 0;
  const devtools = createServer((request, response) => {
    if (ready) response.writeHead(404).end('Not found');
    else { probes++; request.socket.destroy(); }
  });
  await listen(devtools);
  t.after(() => close(devtools));
  const port = devtools.address().port;
  const bearer = 'd'.repeat(64), seen = [];
  const desk = createServer((request, response) => {
    seen.push(Date.now());
    response.end(JSON.stringify({ ok: true, result: 'captured', width: 1280, height: 800, image_b64: 'iVBORw==' }));
  });
  await listen(desk);
  const api = await spritesStandIn(root, { spawnerEnv, guestEnv: { PI_DESKTOP_TOKEN: bearer }, relayArgs: ['--desk-port', String(desk.address().port)],
    browserEnv: { SPRITE_SPAWN_SCRIPTS: script, SPRITE_CDP_TOKEN: 'c'.repeat(64) }, browserArgs: ['--cdp-port', String(port)] });
  setEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(tuneSpritesBridges({ cdpPort: String(port), screenWaitMs: String(waitMs) }));
  t.after(async () => { await api.close(); await close(desk); });
  await wakeSprite(name);
  // Left running, with its browser up, the next call wakes nothing.
  if (running) ready = true;
  else await api.stop(name);
  const started = () => waitFor(() => api.log.includes(`POST /v1/sprites/${name}/start`), 5000, `sprite ${name} start did not arrive`, 20);
  return {
    seen, script,
    relay: relayPort => { api.sprites.get(name).port = relayPort; },
    // Where its own relay listens now (it moves at each start).
    relayPort: () => api.sprites.get(name).port,
    // Its relay starts with another key next time, as one made under another
    // platform token does.
    rekey: secret => { api.sprites.get(name).env.SPRITE_RELAY_SECRET = secret; },
    // DevTools answers once the bridge has probed it `afterProbes` times after start; resolves with when.
    up: async (afterProbes = 2) => {
      await started();
      await waitFor(() => probes >= afterProbes || seen.length > 0, 5000, 'DevTools readiness probes did not arrive', 20);
      assert.equal(seen.length, 0, 'a frame was taken before DevTools was ready');
      ready = true;
      return Date.now();
    },
    visit: () => retainedVisit(async () => ({ id: `sprites:${name}`,
      onScreen: (argv, options, context) => screenScript(name, argv.map(arg => arg === '/opt/agent/visit.mjs' ? script : arg), { ...options, existing: true }, context)
    })).execute({ url: 'https://example.com/' }, {}, ctx),
    capture: () => retainedDesktop(async () => ({ onDesk: (action, options) => deskAction(name, action, { ...options, existing: true }) })).tools[0].execute({ action: 'screenshot' }, {}, ctx)
  };
}

test('a just-woken retained screen waits for its browser\'s DevTools, then visits', async t => {
  const screen = await stoppedScreen(t, 'sw-b1-c1');
  const [visited] = await Promise.all([screen.visit(), screen.up()]);
  assert.match(visited.output[0].text, /^Visited https:\/\/example\.com\/\nTitle: Example/);
});

test('a just-woken retained screen whose browser never starts fails, saying so', async t => {
  const screen = await stoppedScreen(t, 'sw-b1-c2', { waitMs: 1000 });
  await assert.rejects(screen.visit(), { message: 'The screen\'s browser did not start within 1 s.' });
});

test('a desktop capture on a just-woken screen is never a frame from before its browser', async t => {
  const screen = await stoppedScreen(t, 'sw-b1-c3', { waitMs: 1000 });
  await assert.rejects(screen.capture(), { message: 'The screen\'s browser did not start within 1 s.' });
  assert.deepEqual(screen.seen, [], 'no frame was taken');
});

test('a desktop capture on a just-woken screen waits until its browser is up', async t => {
  const screen = await stoppedScreen(t, 'sw-b1-c4');
  const [captured, upAt] = await Promise.all([screen.capture(), screen.up()]);
  assert.equal(captured.output[0].text, 'captured (1280x800)');
  assert.ok(screen.seen.length === 1 && screen.seen[0] >= upAt, 'the frame was taken after DevTools was ready');
});

// A relay made before AGENT-BROWSER and AGENT-DESK reads the hello and
// closes; waiting never helps there, and making the computer again would lose
// what its browser keeps, so an operator updates its image. Its key is right:
// like every relay since 7 Nov 2026, it still starts the computer's daemon
// (AGENT-RELAY).
test('a retained screen whose relay predates its scripts does nothing and asks for an operator', async t => {
  const screen = await stoppedScreen(t, 'sw-b1-c5');
  let current;
  const old = createTcpServer(socket => {
    socket.on('error', () => {});
    socket.once('data', first => {
      if (!first.toString('latin1').startsWith('AGENT-RELAY ')) return void socket.destroy();
      const back = connect(current, '127.0.0.1', () => { back.write(first); socket.pipe(back).pipe(socket); });
      back.on('error', () => socket.destroy());
      socket.on('close', () => back.destroy());
    });
  });
  await listen(old);
  t.after(() => close(old));
  await wakeSprite('sw-b1-c5');
  current = screen.relayPort();
  screen.relay(old.address().port);
  const message = 'This computer\'s image is older than its screen tools, so nothing was done. Ask an operator to update it.';
  await assert.rejects(screen.visit(), { message });
  await assert.rejects(screen.capture(), { message });
  assert.deepEqual(screen.seen, [], 'no frame was taken');
});

// A relay given another key (a computer moved to a platform with another
// token) hangs up on every hello, as one too old for its screen does. A
// refused key is said to be one, never an image older than its screen tools.
test('a retained screen whose relay refuses its key says so, never that its image is old', async t => {
  const screen = await stoppedScreen(t, 'sw-b1-c10');
  screen.rekey('e'.repeat(64));
  const message = 'This computer refused its relay key, so nothing was done. Ask an operator to renew its key.';
  await assert.rejects(screen.visit(), { message });
  await assert.rejects(screen.capture(), { message });
  assert.deepEqual(screen.seen, [], 'no frame was taken');
});

// A probe the guest cannot run says nothing about the browser, so it is never
// taken for one that answered.
test('a just-woken retained screen whose readiness probe cannot run does nothing, saying so', async t => {
  const visiting = await stoppedScreen(t, 'sw-b1-c6', { spawnerEnv: { PATH: '/nonexistent' } });
  await assert.rejects(visiting.visit(), { message: NOT_CHECKED });
  const capturing = await stoppedScreen(t, 'sw-b1-c7', { spawnerEnv: { PATH: '/nonexistent' } });
  await assert.rejects(capturing.capture(), { message: NOT_CHECKED });
  assert.deepEqual(capturing.seen, [], 'no frame was taken');
});
const NOT_CHECKED = 'The screen\'s browser could not be checked (the readiness probe did not run), so nothing was done.';

// The bridge's wake line says how it found the Sprite, never why it exited: a
// bridge that wrote it and then died with no line of its own is quoted as
// saying nothing.
test('a browser bridge that dies after its wake line is never quoted as saying it', async t => {
  const screen = await stoppedScreen(t, 'sw-b1-c13', { running: true });
  await screen.visit();
  const ran = await screenScript('sw-b1-c13', ['node', screen.script], { existing: true, maxBytes: 8 });
  assert.deepEqual(ran, { ok: false, error: { code: 'screen_failed', message: 'The screen\'s browser did not answer.' } });
});

// A visit that could not run its browser says the retained screen is
// unavailable, and why: the visit's own exit, and whether the bridge woke the
// Sprite (so waited for its browser) or found it running.
test('an unavailable retained screen says the visit\'s exit and whether the bridge woke its Sprite', async t => {
  const woken = await stoppedScreen(t, 'sw-b1-c11', { visitExit: 3 });
  const [visited] = await Promise.allSettled([woken.visit(), woken.up()]);
  assert.equal(visited.reason?.message,
    'The retained screen is unavailable. Its browser did not open the page (exit 3; the Sprite was just woken). Ask your owner to check this agent\'s computer.');
  // The first call after the wake still reports woke (from --woken); without
  // waitForBrowser on a running Sprite, screenScript reports woke: false, and
  // retainedVisit's second try (with waitForBrowser: true / --woken) reports woke.
  const awake = await stoppedScreen(t, 'sw-b1-c12', { running: true, visitExit: 127 });
  const directly = await screenScript('sw-b1-c12', ['node', awake.script], { existing: true }, ctx);
  assert.deepEqual(directly, { ok: true, value: { exitCode: 127, woke: true } });
  const alreadyUp = await screenScript('sw-b1-c12', ['node', awake.script], { existing: true }, ctx);
  assert.deepEqual(alreadyUp, { ok: true, value: { exitCode: 127, woke: false } });
  await assert.rejects(awake.visit(), { message:
    'The retained screen is unavailable. Its browser did not open the page (exit 127; the Sprite was just woken). Ask your owner to check this agent\'s computer.' });
});

// A probe that never answers (here a guest whose node hangs) times out on the
// bridge's socket: that is not checked, never up.
test('a just-woken retained screen whose readiness probe times out does nothing, saying so', async t => {
  const bin = await privateDir('omakase-screen-hang-');
  await writeFile(join(bin, 'node'), '#!/bin/sh\nexec sleep 600\n');
  await chmod(join(bin, 'node'), 0o755);
  const hanging = { spawnerEnv: { PATH: `${bin}:/usr/bin:/bin` }, waitMs: 1000 };
  const visiting = await stoppedScreen(t, 'sw-b1-c8', hanging);
  await assert.rejects(visiting.visit(), { message: NOT_CHECKED });
  const capturing = await stoppedScreen(t, 'sw-b1-c9', hanging);
  await assert.rejects(capturing.capture(), { message: NOT_CHECKED });
  assert.deepEqual(capturing.seen, [], 'no frame was taken');
});

test('aborting context stops deskAction and screenScript promptly', { timeout: 30000 }, async t => {
  const root = await privateDir('omakase-screen-abort-');
  const script = join(root, 'hang.mjs');
  const scriptReadyFile = join(root, 'hang.ready');
  await writeFile(script,
    `import { writeFileSync } from 'node:fs';\nwriteFileSync(${JSON.stringify(scriptReadyFile)}, '1');\nprocess.stdin.resume();\n`);
  let deskHits = 0;
  const deskHit = Promise.withResolvers();
  const desk = createServer(() => { deskHits++; deskHit.resolve(); });
  await listen(desk);
  t.after(() => close(desk));
  const devtools = createServer((_req, res) => res.writeHead(404).end('Not found'));
  await listen(devtools);
  t.after(() => close(devtools));
  const api = await spritesStandIn(root, {
    guestEnv: { PI_DESKTOP_TOKEN: 'd'.repeat(64) }, relayArgs: ['--desk-port', String(desk.address().port)],
    browserEnv: { SPRITE_SPAWN_SCRIPTS: script, SPRITE_CDP_TOKEN: 'c'.repeat(64) }, browserArgs: ['--cdp-port', String(devtools.address().port)]
  });
  setEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(tuneSpritesBridges({ cdpPort: String(devtools.address().port) }));
  t.after(() => api.close());
  const name = 'sw-abort-c1';
  await wakeSprite(name);

  // Pre-aborted signal never spawns a bridge.
  const pre = new AbortController();
  pre.abort(new Error('already stopped'));
  await assert.rejects(deskAction(name, { action: 'screenshot' }, { timeoutMs: 20000 }, { abortSignal: pre.signal }), /already stopped/);
  const preScript = await screenScript(name, ['node', script], { timeout: 20 }, { abortSignal: pre.signal });
  assert.deepEqual(preScript, { ok: false, error: { code: 'aborted', message: 'aborted' } });
  assert.equal(deskHits, 0);

  // In-flight deskAction stops once aborted after reaching the desk server.
  const deskAbort = new AbortController();
  const deskPending = deskAction(name, { action: 'screenshot' }, { timeoutMs: 20000 }, { abortSignal: deskAbort.signal });
  await waitFor(deskHit.promise, BOUND_MS, 'deskAction did not reach desk server');
  deskAbort.abort(new Error('user stopped'));
  await waitFor(assert.rejects(deskPending, /user stopped/), BOUND_MS, 'deskAction did not reject on abort');

  // In-flight screenScript stops once aborted after hang.mjs signals ready.
  const scriptAbort = new AbortController();
  const scriptPending = screenScript(name, ['node', script], { timeout: 20 }, { abortSignal: scriptAbort.signal });
  await waitFor(() => existsSync(scriptReadyFile), BOUND_MS, 'hang.mjs did not signal ready');
  scriptAbort.abort(new Error('user stopped'));
  const ran = await waitFor(scriptPending, BOUND_MS, 'screenScript did not stop on abort');
  assert.deepEqual(ran, { ok: false, error: { code: 'aborted', message: 'aborted' } });
});

test('waitFor rejects loudly at its bound when a latch or predicate never signals', async () => {
  await assert.rejects(waitFor(new Promise(() => {}), 10, 'stuck latch'), /stuck latch after 0\.01s/);
  await assert.rejects(waitFor(() => false, 10, () => 'stuck predicate', 5), /stuck predicate after 0\.01s/);
});
