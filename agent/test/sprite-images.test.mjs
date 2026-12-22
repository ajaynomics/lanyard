// Each Sprite's real image, as the Sprites platform's own record of it says
// (its GET /v1/sprites/<name>), told to Rails when the sidecar makes or starts
// it, so a computer is judged by what its Sprites run, not by the image it was
// made with (docs/computers.md, "An older image").
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFile } from 'node:child_process';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { spritesComputers, wakeSprite } from '../computers.mjs';
import { createRuntime } from '../runtime.mjs';
import { railsCallbacks } from '../server.mjs';
import { spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';

const BRIDGE = join(dirname(fileURLToPath(import.meta.url)), '..', 'sprites-bridge.mjs');
const NEWER = 'registry.example/acme/durable-assistants-agent:newer';

function spritesEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

const bridge = (api, image, ...args) => new Promise(resolve => execFile(process.execPath, [BRIDGE, ...args],
  { env: { PATH: process.env.PATH, SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: image } },
  (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout, stderr })));

test('the image goes to Rails\' private callback with its bearer', async () => {
  const calls = [];
  const fetch = async (url, options) => { calls.push({ url: String(url), method: options.method, authorization: options.headers.authorization,
    body: JSON.parse(options.body) }); return new Response(null, { status: 204 }); };
  const report = { actorId: '1', workspaceId: '2', conversationId: '12', image: 'registry.example/acme/durable-assistants-agent:test' };
  await railsCallbacks({ railsUrl: 'http://127.0.0.1:9', railsToken: 'synthetic-rails-token-456789' }, fetch).spriteImage(report);
  assert.deepEqual(calls, [{ url: 'http://127.0.0.1:9/agent/sprite_images', method: 'POST', authorization: 'Bearer synthetic-rails-token-456789', body: report }]);
});

test('a wake says the image the platform has for the Sprite it made or started; a lookup says it without waking', async t => {
  const api = await spritesStandIn(await privateDir('omakase-sprite-images-wake-'));
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(() => api.close());

  assert.equal(await wakeSprite('si-b1-c1'), api.image, 'made');
  await api.stop('si-b1-c1');
  // The platform's record, not this sidecar's setting: the Sprite keeps what it was made with.
  api.sprites.get('si-b1-c1').image = 'registry.example/acme/durable-assistants-agent:older';
  const looked = await bridge(api, api.image, 'si-b1-c1', 'state');
  assert.equal(looked.stdout, 'stopped\nregistry.example/acme/durable-assistants-agent:older\n');
  assert.equal(api.sprites.get('si-b1-c1').state, 'stopped', 'a lookup wakes nothing');
  assert.equal(await wakeSprite('si-b1-c1'), 'registry.example/acme/durable-assistants-agent:older', 'started');
  assert.equal((await bridge(api, api.image, 'si-b1-c2', 'state')).stdout, 'missing\n', 'no Sprite, no image');
});

test('the sidecar tells Rails the image of each Sprite it makes or starts, and the new one after a remake', async t => {
  const api = await spritesStandIn(await privateDir('omakase-sprite-images-told-'));
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const told = [];
  const computers = spritesComputers({ idleMs: 300, token: api.token, image: api.image, onLog: () => {}, onImage: (name, image) => told.push([name, image]) });
  t.after(async () => { computers.close(); await api.close(); });
  // A request on the Sprite: a connection that went idle wakes it for this. One
  // sent just as the idle bridge exits is lost with it, and is sent again.
  const use = name => waitFor(async () => (await (await computers.env(name)).exec('true', {}, ctx)).ok, 30000, `sprite ${name} did not answer exec`, 25);
  const toldAfter = async before => { await waitFor(() => told.length > before, 5000, 'sprite image callback did not fire', 25); return told.at(-1); };

  await use('si-b2-c1');
  assert.deepEqual(await toldAfter(0), ['si-b2-c1', api.image], 'made');
  await waitFor(() => api.connections() === 0, 5000, 'sprite bridge did not disconnect when idle', 25);
  await api.stop('si-b2-c1');
  let before = told.length;
  await use('si-b2-c1');
  assert.ok(api.log.includes('POST /v1/sprites/si-b2-c1/start'));
  assert.deepEqual(await toldAfter(before), ['si-b2-c1', api.image], 'started');

  // An operator remakes it from the image the install runs now (docs/agent.md).
  await waitFor(() => api.connections() === 0, 5000, 'sprite bridge did not disconnect when idle', 25);
  api.approve(NEWER);
  const remade = await bridge(api, NEWER, 'si-b2-c1', 'remake');
  assert.equal(remade.code, 0, remade.stderr);
  assert.equal(remade.stdout.trim(), 'remade with 2048 MiB', 'the operator\'s line is unchanged');
  before = told.length;
  await use('si-b2-c1');
  assert.deepEqual(await toldAfter(before), ['si-b2-c1', NEWER], 'remade');
});

test('a conversation\'s Sprite image reaches Rails with its scope when the run makes it; the lookup Rails asks for carries it too', async t => {
  const api = await spritesStandIn(await privateDir('omakase-sprite-images-rails-'));
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-sprite-images-bot-');
  const reports = [];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image } }, {
    ...scriptedProvider([message(call('bash', { command: 'true' }), { stopReason: 'toolUse' }), message('done')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {},
    spriteImage: async report => { reports.push(report); } });
  t.after(async () => { await runtime.close(); await api.close(); });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sub = await runtime.submit(id, { ...scope, requestId: 'shell', content: 'hi',
    definition: definition({ computer: { provider: 'sprites', name: 'si-b3' } }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  await waitFor(() => reports.length > 0, 5000, 'sprite image report did not reach Rails', 25);
  assert.deepEqual(reports, [{ ...scope, conversationId: String(id), image: api.image }]);

  // What Rails asks to fill in a Sprite it has no image for: a lookup, which wakes nothing.
  await api.stop(`si-b3-c${id}`);
  assert.deepEqual(await runtime.computer(id, scope, 'si-b3'), { waking: null, state: 'stopped', image: api.image, lastActiveAt: null });
  assert.equal(api.sprites.get(`si-b3-c${id}`).state, 'stopped');
  const other = await runtime.create({ ...scope, requestId: 'other' });
  assert.deepEqual(await runtime.computer(other.id, scope, 'si-b3'), { waking: null, state: 'missing', image: null, lastActiveAt: null }, 'no Sprite: nothing to fill');
});

test('a halted stand-in Sprite clears its private address and port in GET /v1/sprites/<name>', async t => {
  const api = await spritesStandIn(await privateDir('omakase-sprite-halt-'));
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(() => api.close());

  await wakeSprite('si-h1-c1');
  const running = await fetch(`${api.url}/v1/sprites/si-h1-c1`, { headers: { Authorization: `Bearer ${api.token}` } }).then(r => r.json());
  assert.equal(running.state, 'running');
  assert.equal(running.ip, '127.0.0.1');
  assert.equal(typeof running.port, 'number');

  await api.stop('si-h1-c1');
  const stopped = await fetch(`${api.url}/v1/sprites/si-h1-c1`, { headers: { Authorization: `Bearer ${api.token}` } }).then(r => r.json());
  assert.equal(stopped.state, 'stopped');
  assert.equal(stopped.ip, undefined, 'stopped Sprite has no ip');
  assert.equal(stopped.port, undefined, 'stopped Sprite must not report its old closed port');

  await wakeSprite('si-h1-c1');
  await api.cold('si-h1-c1');
  const cold = await fetch(`${api.url}/v1/sprites/si-h1-c1`, { headers: { Authorization: `Bearer ${api.token}` } }).then(r => r.json());
  assert.equal(cold.state, 'cold');
  assert.equal(cold.ip, undefined, 'cold Sprite has no ip');
  assert.equal(cold.port, undefined, 'cold Sprite must not report its old closed port');
});

test('a failing onImage callback during wake is reported through logError with class and id only without breaking the wake', async t => {
  const api = await spritesStandIn(await privateDir('omakase-sprite-image-fail-'));
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const reported = [];
  const computers = spritesComputers({
    token: api.token,
    image: api.image,
    onLog: () => {},
    logError: (line, opts) => reported.push({ line: String(line), category: opts?.category }),
    onImage: async () => { throw Object.assign(new TypeError('sprite_image_secret_canary'), { status: 502 }); }
  });
  t.after(async () => { computers.close(); await api.close(); });

  await waitFor(async () => (await (await computers.env('si-fail-c1')).exec('true', {}, ctx)).ok, 30000, 'sprite did not answer exec', 25);
  await waitFor(() => reported.some(r => r.category === 'sprite_image_report_failed'), 2000, 'onImage failure was not reported through logError', 25);
  const entry = reported.find(r => r.category === 'sprite_image_report_failed');
  assert.ok(entry.line.includes('si-fail-c1') && entry.line.includes('TypeError: '), entry.line);
});

test('repeated onImage failures with the same error class for one Sprite report once until the error changes or succeeds', async t => {
  const api = await spritesStandIn(await privateDir('omakase-sprite-image-dedup-'));
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const reported = [];
  let mode = '403';
  let wakes = 0;
  let settled = Promise.resolve();
  const computers = spritesComputers({
    token: api.token,
    image: api.image,
    onLog: () => {},
    logError: (line, opts) => reported.push({ line: String(line), category: opts?.category }),
    onImage: () => {
      wakes += 1;
      const run = (async () => {
        if (mode === '403') throw Object.assign(new Error('rails_callback_failed'), { status: 403 });
        if (mode === '502') throw Object.assign(new TypeError('sprite_image_secret_canary'), { status: 502 });
      })();
      settled = run.catch(() => {});
      return run;
    }
  });
  t.after(async () => { computers.close(); await api.close(); });

  const wakeOnce = async expectedWakes => {
    await waitFor(async () => (await (await computers.env('si-dedup-c1')).exec('true', {}, ctx)).ok, 30000, 'sprite did not answer exec', 25);
    await waitFor(() => wakes >= expectedWakes, 10000, `wake ${expectedWakes} did not invoke onImage`, 25);
    await settled;
    for (let i = 0; i < 5; i += 1) await Promise.resolve();
  };

  await wakeOnce(1);
  await waitFor(() => reported.length === 1, 2000, 'first 403 onImage failure was not reported', 25);
  assert.match(reported[0].line, /si-dedup-c1.*Error: /);
  assert.equal(reported[0].category, 'sprite_image_report_failed');

  await api.stop('si-dedup-c1');
  await wakeOnce(2);
  assert.equal(reported.length, 1, 'same error class on subsequent wake must not re-report');

  mode = 'ok';
  await api.stop('si-dedup-c1');
  await wakeOnce(3);
  assert.equal(reported.length, 1);

  mode = '403';
  await api.stop('si-dedup-c1');
  await wakeOnce(4);
  await waitFor(() => reported.length === 2, 2000, '403 failure after recovery was not reported again', 25);
  assert.match(reported[1].line, /si-dedup-c1.*Error: /);

  mode = '502';
  await api.stop('si-dedup-c1');
  await wakeOnce(5);
  await waitFor(() => reported.length === 3, 2000, 'changed error class was not reported', 25);
  assert.match(reported[2].line, /si-dedup-c1.*TypeError: /);
});

test('destroying a Sprite clears its remembered onImage failure so a recreated Sprite reports the same failure again', async t => {
  const api = await spritesStandIn(await privateDir('omakase-sprite-image-destroy-'));
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const reported = [];
  let wakes = 0;
  let settled = Promise.resolve();
  const computers = spritesComputers({
    token: api.token,
    image: api.image,
    onLog: () => {},
    logError: (line, opts) => reported.push({ line: String(line), category: opts?.category }),
    onImage: () => {
      wakes += 1;
      const run = Promise.reject(Object.assign(new Error('rails_callback_failed'), { status: 403 }));
      settled = run.catch(() => {});
      return run;
    }
  });
  t.after(async () => { computers.close(); await api.close(); });

  const wakeOnce = async expectedWakes => {
    await waitFor(async () => (await (await computers.env('si-destroy-c1')).exec('true', {}, ctx)).ok, 30000, 'sprite did not answer exec', 25);
    await waitFor(() => wakes >= expectedWakes, 10000, `wake ${expectedWakes} did not invoke onImage`, 25);
    await settled;
    for (let i = 0; i < 5; i += 1) await Promise.resolve();
  };

  await wakeOnce(1);
  await waitFor(() => reported.length === 1, 2000, 'initial onImage failure was not reported', 25);
  assert.match(reported[0].line, /si-destroy-c1.*Error: /);
  assert.equal(reported[0].category, 'sprite_image_report_failed');

  await computers.destroy('si-destroy-c1');
  await wakeOnce(2);
  await waitFor(() => reported.length === 2, 2000, 'same onImage failure after destroy was not reported again', 25);
  assert.match(reported[1].line, /si-destroy-c1.*Error: /);
});
