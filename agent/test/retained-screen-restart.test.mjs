// A retained screen's Sprite is woken first by a wake of its own
// (computers.mjs wakeKept), which may restart it for its guest files or its
// relay key. The screen script after it found the Sprite running, took it for
// one long up, and ran before its browser did: visit.mjs exited 3 and the
// visit said "The retained screen is unavailable." A Sprite a wake started or
// restarted is waited for as one the screen's own bridge woke is
// (sprites-bridge.mjs screenReady), so the script runs once, after DevTools answers.
import assert from 'node:assert/strict';
import test from 'node:test';
import { appendFile, readFile, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { spritesComputers, wakeSprite } from '../computers.mjs';
import { retainedVisit } from '../browser.mjs';
import { retainedDesktop } from '../desktop.mjs';
import { guestBatches } from '../guest-files.mjs';
import { spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';

const VERSION = '/opt/agent/.guest-version';
const ENVIRONMENT = '/etc/sprite/environment';

function setEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}
const listen = server => new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const close = server => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); });

// A stopped retained Sprite, kept beside an SSH computer with its image not
// kept, so a visit or desktop action wakes it first with its guest files.
// `as`: 'current' (nothing to restart for), 'old files' or 'old key'. Its
// screen's browser answers DevTools only once two asks have been refused since
// its last start, as one still starting does: no clock, no sleep.
async function retainedScreen(t, name, as) {
  const root = await privateDir('omakase-screen-restart-');
  const runs = join(root, 'runs');
  await writeFile(runs, '');
  let api, asked = 0, starts = 0;
  const devtools = createServer((request, response) => {
    const now = api.log.filter(line => line === `POST /v1/sprites/${name}/start`).length;
    if (now !== starts) { starts = now; asked = 0; }
    if (++asked > 2) response.writeHead(404).end('Not found');
    else request.socket.destroy();
  });
  await listen(devtools);
  t.after(() => close(devtools));
  const port = devtools.address().port;
  // As visit.mjs does: exit 3 when the screen's browser is not running.
  const script = join(root, 'visit.mjs');
  await writeFile(script, `import { appendFileSync } from 'node:fs';\nappendFileSync(${JSON.stringify(runs)}, 'run\\n');\n` +
    `try { await fetch('http://127.0.0.1:${port}/json/version'); } catch { process.exit(3); }\n` +
    'process.stdout.write(JSON.stringify({ title: "Example", text: "Hello", screenshot: "AAAA" }) + "\\n");\n');
  const seen = [];
  const desk = createServer(async (request, response) => {
    seen.push(await fetch(`http://127.0.0.1:${port}/json/version`).then(() => 'up', () => 'down'));
    response.end(JSON.stringify({ ok: true, result: 'captured', width: 1280, height: 800, image_b64: 'iVBORw==' }));
  });
  await listen(desk);
  t.after(() => close(desk));
  api = await spritesStandIn(root, { guestFiles: true,
    guestEnv: { SPRITE_DESK_PORT: String(desk.address().port), PI_DESKTOP_TOKEN: 'd'.repeat(64) },
    browserEnv: { SPRITE_SPAWN_SCRIPTS: script, SPRITE_CDP_TOKEN: 'c'.repeat(64), SPRITE_CDP_PORT: String(port) } });
  setEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image, SPRITES_IDLE_MS: '400',
    SPRITES_CDP_PORT: String(port), SPRITES_SCREEN_WAIT_MS: '15000' });
  t.after(() => api.close());

  await wakeSprite(name);
  const { files } = api.sprites.get(name);
  const current = Buffer.from((await guestBatches()).versionFile.content_b64, 'base64');
  files.set(VERSION, { content: as === 'old files' ? Buffer.from('an older version\n') : current, mode: 420, owner: 'root:root' });
  if (as === 'old key') files.set(ENVIRONMENT, { content: Buffer.from(`export PORT='8080'\nexport SPRITE_RELAY_SECRET='${'e'.repeat(64)}'\n`), mode: 384, owner: 'root:root' });
  await api.stop(name);

  const computers = spritesComputers({ token: api.token, image: api.image, onLog: () => {} });
  t.after(() => computers.close());
  const retained = computers.retained(name, { keepImage: false });
  const mark = api.log.length;
  return {
    restarts: () => api.log.slice(mark).filter(line => line === `POST /v1/sprites/${name}/stop`).length,
    runs: async () => (await readFile(runs, 'utf8')).split('\n').filter(Boolean).length,
    seen,
    visit: () => retainedVisit(async () => ({ id: retained.id,
      onScreen: (argv, options, context) => retained.onScreen(argv.map(arg => arg === '/opt/agent/visit.mjs' ? script : arg), options, context)
    })).execute({ url: 'https://example.com/' }, {}, ctx),
    capture: () => retainedDesktop(async () => retained).tools[0].execute({ action: 'screenshot' }, {}, ctx)
  };
}

for (const [as, restarts] of [['old files', 1], ['old key', 1], ['current', 0]]) {
  // Quarantined: the old-files case alone, flaky on main (screen_failed at :93). Owner: core, hunting its cause
  // on fix/sidecar-says-why, which removes this skip.
  const skip = as === 'old files' && 'quarantined: flaky on main (screen_failed); owner core, fix/sidecar-says-why';
  test(`a visit whose wake started its retained screen (${as}) waits for the browser, then visits once`, { skip }, async t => {
    const screen = await retainedScreen(t, `rs-w1-${as.replace(' ', '-')}`, as);
    const visited = await screen.visit();
    assert.match(visited.output[0].text, /^Visited https:\/\/example\.com\/\nTitle: Example/);
    assert.equal(screen.restarts(), restarts);
    assert.equal(await screen.runs(), 1, 'the visit ran once, after its browser was up');
  });
}

test('a desktop capture whose wake restarted its retained screen for its files waits for the browser', async t => {
  const screen = await retainedScreen(t, 'rs-w2-c1', 'old files');
  const captured = await screen.capture();
  assert.equal(captured.output[0].text, 'captured (1280x800)');
  assert.equal(screen.restarts(), 1);
  assert.deepEqual(screen.seen, ['up'], 'the frame was taken after DevTools was ready');
});
