// A retained screen whose Chromium is still starting: its Sprite restarted
// for its guest files, or cdp.mjs starting a crashed Chromium again. cdp.mjs
// holds DevTools' port from boot and answers 503 until Chromium has answered
// on its pipe; the readiness probe took that answer for a browser that was up,
// and a visit then found none (visit.mjs exit 3), saying only "The retained
// screen is unavailable." Here DevTools answers 503 to its first asks, counted,
// then as cdp.mjs does to anyone without its token: 404. No clock, no sleep.
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFile } from 'node:child_process';
import { readFile, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { spritesComputers, tuneSpritesBridges } from '../computers.mjs';
import { retainedVisit } from '../browser.mjs';
import { logOnFailure, spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';

const BRIDGE = fileURLToPath(new URL('../sprites-bridge.mjs', import.meta.url));
const listen = server => new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const close = server => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); });

function setEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

// A retained Sprite kept beside an SSH computer, reached as runtime.mjs does
// (spritesComputers' `retained`, its image's keeping unsaid). `starting`: how
// many asks DevTools answers 503 before its browser is up. `stopped`: left
// stopped, so the visit's own bridge wakes it; else running, woken by a bridge
// of its own process, so nothing here took it for one just woken.
async function retainedScreen(t, name, { starting, stopped = false, waitMs = 15000 }) {
  const root = await privateDir('omakase-visit-recovery-');
  const runs = join(root, 'runs');
  await writeFile(runs, '');
  let asked = 0;
  const devtools = createServer((request, response) => {
    if (++asked <= starting) response.writeHead(503, { 'content-type': 'text/plain' }).end('the browser is not running');
    else response.writeHead(404).end('Not found');
  });
  await listen(devtools);
  t.after(() => close(devtools));
  const port = devtools.address().port;
  // As visit.mjs does: exit 3, saying why, when the screen's browser does not answer.
  const script = join(root, 'visit.mjs');
  await writeFile(script, `import { appendFileSync } from 'node:fs';\nappendFileSync(${JSON.stringify(runs)}, 'run\\n');\n` +
    `const version = await fetch('http://127.0.0.1:${port}/json/version');\n` +
    'if (version.status === 503) { process.stderr.write(`The screen\'s browser is not running (status ${version.status}).\\n`); process.exit(3); }\n' +
    'process.stdout.write(JSON.stringify({ title: "Shop", text: "Basket", screenshot: "AAAA" }) + "\\n");\n');
  const api = await spritesStandIn(root, { browserEnv: { SPRITE_SPAWN_SCRIPTS: script, SPRITE_CDP_TOKEN: 'c'.repeat(64) }, browserArgs: ['--cdp-port', String(port)] });
  setEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(tuneSpritesBridges({ cdpPort: String(port), screenWaitMs: String(waitMs) }));
  t.after(() => api.close());
  await new Promise((resolve, reject) => execFile(process.execPath, [BRIDGE, name, 'wake'], { env: process.env },
    error => error ? reject(error) : resolve()));
  if (stopped) await api.stop(name);
  asked = 0;
  const computers = spritesComputers({ token: api.token, image: api.image, onLog: logOnFailure(t) });
  t.after(() => computers.close());
  const retained = computers.retained(name);
  return {
    asked: () => asked,
    runs: async () => (await readFile(runs, 'utf8')).split('\n').filter(Boolean).length,
    visit: () => retainedVisit(async () => ({ id: retained.id,
      onScreen: (argv, options, context) => retained.onScreen(argv.map(arg => arg === '/opt/agent/visit.mjs' ? script : arg), options, context)
    })).execute({ url: 'https://shop.example.test/' }, {}, ctx)
  };
}

test('a retained screen woken while its browser is still starting waits for the browser, then visits once', async t => {
  const screen = await retainedScreen(t, 'rv-b1-c1', { starting: 2, stopped: true });
  const visited = await screen.visit();
  assert.match(visited.output[0].text, /^Visited https:\/\/shop\.example\.test\/\nTitle: Shop/);
  assert.equal(await screen.runs(), 1, 'the visit ran once, after its browser answered');
});

test('a running retained screen whose browser is restarting waits for it once, then visits on it', async t => {
  const screen = await retainedScreen(t, 'rv-b1-c2', { starting: 3 });
  const visited = await screen.visit();
  assert.match(visited.output[0].text, /^Visited https:\/\/shop\.example\.test\/\nTitle: Shop/);
  assert.equal(await screen.runs(), 2, 'once as it was, once after its browser answered');
});

test('a retained screen whose browser never comes back fails after one wait, saying so, and never loops', async t => {
  const screen = await retainedScreen(t, 'rv-b1-c3', { starting: Infinity, waitMs: 1000 });
  await assert.rejects(screen.visit(), { message: 'The screen\'s browser did not start within 1 s.' });
  assert.equal(await screen.runs(), 1, 'the second visit never ran without its browser');
});
