// computers.mjs's guards on a Sprite that no test held, through
// spritesComputers and screenScript against the platform stand-in: a kept
// Sprite's screen never makes one, Rails hears only an image a wake reports,
// a screen script's stderr reaches the caller as stderr, and a script still
// running when another ends is still under way.
import assert from 'node:assert/strict';
import { writeFile } from 'node:fs/promises';
import { createServer as createHttpServer } from 'node:http';
import { once } from 'node:events';
import { join } from 'node:path';
import test from 'node:test';
import { screenScript, spritesComputers, wakeSprite, tuneSpritesBridges } from '../computers.mjs';
import { logOnFailure, spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';

function spritesEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

const made = api => api.log.filter(line => line === 'POST /v1/sprites').length;

test("a kept Sprite's screen that is gone is not made again", async t => {
  const root = await privateDir('computers-kept-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const computers = spritesComputers({ token: api.token, image: api.image, onLog: logOnFailure(t) });
  t.after(async () => { computers.close(); await api.close(); });

  const child = await computers.screen('ss-kept-c1', undefined, { existing: true });
  await once(child, 'close');
  assert.equal(made(api), 0);
  assert.equal(api.sprites.has('ss-kept-c1'), false);
});

test('Rails hears the image a wake reports, and nothing from a wake that reports none', async t => {
  const root = await privateDir('computers-image-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const heard = [];
  const computers = spritesComputers({ token: api.token, image: api.image, onLog: logOnFailure(t), onImage: (name, image) => { heard.push([name, image]); } });
  t.after(async () => { computers.close(); await api.close(); });

  (await computers.screen('ss-image-c1')).kill();
  assert.deepEqual(heard, [['ss-image-c1', api.image]]);
  api.sprites.get('ss-image-c1').image = null;
  (await computers.screen('ss-image-c1')).kill();
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(heard, [['ss-image-c1', api.image]]);
});

// A Sprite whose screen runs `script`: `slow` waits on `/hold`, `warn` writes to stderr.
async function screenSprite(t, prefix) {
  const root = await privateDir(prefix);
  const script = join(root, 'script.mjs');
  await writeFile(script, 'import { get } from "node:http";\n' +
    'const [how, holdUrl] = process.argv.slice(2);\n' +
    'if (how === "warn") process.stderr.write("a made-up warning\\n");\n' +
    'if (how === "slow") {\n' +
    '  get(holdUrl, res => { res.resume(); res.on("end", () => process.stdout.write("slow done\\n")); }).on("error", () => process.exit(1));\n' +
    '} else {\n' +
    '  process.stdout.write(how + " done\\n");\n' +
    '}\n');
  let markHeld, releaseHold;
  const held = new Promise(resolve => { markHeld = resolve; });
  const gate = new Promise(resolve => { releaseHold = resolve; });
  const devtools = createHttpServer((request, response) => {
    if (request.url === '/hold') {
      markHeld();
      gate.then(() => response.end('released'));
      return;
    }
    response.end();
  });
  devtools.listen(0, '127.0.0.1');
  await once(devtools, 'listening');
  const port = String(devtools.address().port);
  const holdUrl = `http://127.0.0.1:${port}/hold`;
  const api = await spritesStandIn(root, { browserEnv: { SPRITE_SPAWN_SCRIPTS: script, SPRITE_CDP_TOKEN: 'c'.repeat(64) }, browserArgs: ['--cdp-port', port] });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(tuneSpritesBridges({ cdpPort: port }));
  t.after(async () => { releaseHold(); await api.close(); devtools.closeAllConnections?.(); devtools.close(); });
  return { api, script, holdUrl, held, releaseHold };
}

test("a screen script's stderr reaches its caller as stderr", async t => {
  const { script } = await screenSprite(t, 'computers-stderr-');
  const heard = [];
  const ran = await screenScript('ss-warn-c1', ['node', script, 'warn'], { onOutput: (text, _ctx, info) => { heard.push([info.stream, text]); } });
  assert.equal(ran.ok, true, JSON.stringify(ran));
  assert.deepEqual(heard, [['stdout', 'warn done\n'], ['stderr', 'a made-up warning\n']]);
});

test('a screen script still running when another on its Sprite ends is still under way: a wake leaves its guest files', async t => {
  const { script, holdUrl, held, releaseHold } = await screenSprite(t, 'computers-under-way-');
  await wakeSprite('ss-busy-c1');
  const slow = screenScript('ss-busy-c1', ['node', script, 'slow', holdUrl], {});
  await held;
  assert.equal((await screenScript('ss-busy-c1', ['node', script, 'quick'], {})).ok, true);
  const said = [];
  await wakeSprite('ss-busy-c1', undefined, { guestFiles: true, onLog: text => { said.push(text); } });
  assert.match(said.join(''), /guest files not checked on ss-busy-c1: a desktop action or screen script is under way/);
  releaseHold();
  assert.equal((await slow).ok, true);
});
