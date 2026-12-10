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
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { quarantinedBridgeCrash } from './quarantine.mjs';

const BRIDGE = join(dirname(fileURLToPath(import.meta.url)), '..', 'sprites-bridge.mjs');
const NEWER = 'registry.example/acme/durable-assistants-agent:newer';

const eventually = async (check, ms = 5000) => {
  const end = Date.now() + ms;
  while (Date.now() < end) { if (await check()) return true; await new Promise(r => setTimeout(r, 25)); }
  return false;
};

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

test('a wake says the image the platform has for the Sprite it made or started; a lookup says it without waking', async t => quarantinedBridgeCrash(t, async () => {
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
}));

test('the sidecar tells Rails the image of each Sprite it makes or starts, and the new one after a remake', async t => quarantinedBridgeCrash(t, async () => {
  const api = await spritesStandIn(await privateDir('omakase-sprite-images-told-'));
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image, SPRITES_IDLE_MS: '300' });
  const told = [];
  const computers = spritesComputers({ token: api.token, image: api.image, onLog: () => {}, onImage: (name, image) => told.push([name, image]) });
  t.after(async () => { computers.close(); await api.close(); });
  // A request on the Sprite: a connection that went idle wakes it for this. One
  // sent just as the idle bridge exits is lost with it, and is sent again.
  const use = async name => assert.ok(await eventually(async () => (await (await computers.env(name)).exec('true', {}, ctx)).ok, 30000), name);
  const toldAfter = async before => { assert.ok(await eventually(() => told.length > before)); return told.at(-1); };

  await use('si-b2-c1');
  assert.deepEqual(await toldAfter(0), ['si-b2-c1', api.image], 'made');
  assert.ok(await eventually(() => api.connections() === 0), 'idle');
  await api.stop('si-b2-c1');
  let before = told.length;
  await use('si-b2-c1');
  assert.ok(api.log.includes('POST /v1/sprites/si-b2-c1/start'));
  assert.deepEqual(await toldAfter(before), ['si-b2-c1', api.image], 'started');

  // An operator remakes it from the image the install runs now (docs/agent.md).
  assert.ok(await eventually(() => api.connections() === 0), 'idle');
  api.approve(NEWER);
  const remade = await bridge(api, NEWER, 'si-b2-c1', 'remake');
  assert.equal(remade.code, 0, remade.stderr);
  assert.equal(remade.stdout.trim(), 'remade with 2048 MiB', 'the operator\'s line is unchanged');
  before = told.length;
  await use('si-b2-c1');
  assert.deepEqual(await toldAfter(before), ['si-b2-c1', NEWER], 'remade');
}));

test('a conversation\'s Sprite image reaches Rails with its scope when the run makes it; the lookup Rails asks for carries it too', async t => quarantinedBridgeCrash(t, async () => {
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
  assert.ok(await eventually(() => reports.length > 0));
  assert.deepEqual(reports, [{ ...scope, conversationId: String(id), image: api.image }]);

  // What Rails asks to fill in a Sprite it has no image for: a lookup, which wakes nothing.
  await api.stop(`si-b3-c${id}`);
  assert.deepEqual(await runtime.computer(id, scope, 'si-b3'), { waking: null, image: api.image });
  assert.equal(api.sprites.get(`si-b3-c${id}`).state, 'stopped');
  const other = await runtime.create({ ...scope, requestId: 'other' });
  assert.deepEqual(await runtime.computer(other.id, scope, 'si-b3'), { waking: null, image: null }, 'no Sprite: nothing to fill');
}));
