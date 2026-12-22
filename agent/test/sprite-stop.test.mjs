// Rails stops a conversation's Sprite, its files kept, when its computer is
// turned off or switched away or the conversation is archived (ComputerStopJob): POST /v1/conversations/:id/computer/stop. Never a delete,
// never a Sprite still at work, and nothing is made or woken to be stopped.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createServer } from '../server.mjs';
import { spritesStandIn, logOnFailure } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';

const SIDECAR = 'sidecar-token-0123456789';
const scope = { actorId: 'alice', workspaceId: 'one' };

function spritesEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

test('a conversation\'s Sprite is stopped with its files kept, never deleted, never while it is at work, and never made to be stopped', { timeout: 60_000 }, async t => {
  const api = await spritesStandIn(await privateDir('omakase-sprite-stop-'));
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-sprite-stop-cwd-');
  const app = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: SIDECAR, railsToken: 'rails-token-0123456789',
    sprites: { token: api.token, image: api.image, idleMs: 400 } }, {
    ...scriptedProvider([message(call('bash', { command: 'echo kept > kept.txt; sleep 3' }), { stopReason: 'toolUse' }), message('done')]),
    authorize: async s => ({ actorId: s.actorId, workspaceId: s.workspaceId, allowed: true, cwd }), invoke: railsStandIn().invoke,
    onComputerLog: logOnFailure(t), computerRetryMs: [] });
  const { port } = await app.listen(0);
  t.after(async () => { await app.close(); await api.close(); });
  const { id } = await app.runtime.create({ ...scope, requestId: 'create' });
  const name = `ss-p1-c${id}`;
  const stop = (computer = 'ss-p1', more = {}) => fetch(`http://127.0.0.1:${port}/v1/conversations/${id}/computer/stop`, { method: 'POST',
    headers: { authorization: `Bearer ${SIDECAR}`, 'content-type': 'application/json' }, body: JSON.stringify({ ...scope, computer, ...more }) })
    .then(async response => ({ status: response.status, body: await response.json() }));

  const sub = await app.runtime.submit(id, { ...scope, requestId: 'shell', content: 'work',
    definition: definition({ computer: { provider: 'sprites', name: 'ss-p1' } }) });
  await waitFor(async () => api.sprites.get(name)?.state === 'running' && (await app.runtime.snapshot(id, scope)).status === 'running',
    20_000, 'the run did not start on its Sprite', 25);
  const busy = await stop();
  assert.equal(busy.status, 409, JSON.stringify(busy));
  assert.equal(busy.body.error, 'conversation_busy');
  assert.equal(api.sprites.get(name).state, 'running', 'work still running is untouched');

  assert.equal((await (await app.runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  assert.deepEqual(await stop(), { status: 200, body: { stopped: true } });
  assert.equal(api.sprites.get(name).state, 'stopped');
  assert.deepEqual(await stop(), { status: 200, body: { stopped: false } }, 'one already stopped is left as it is');
  assert.equal(api.log.filter(line => line === `POST /v1/sprites/${name}/stop`).length, 1);
  assert.ok(!api.log.some(line => line.startsWith('DELETE ')), api.log.join(', '));
  assert.ok(api.sprites.has(name), 'its files kept');

  // Nothing is made or woken to be stopped: another prefix's Sprite was never made.
  assert.deepEqual(await stop('ss-p2'), { status: 200, body: { stopped: false } });
  assert.ok(!api.sprites.has(`ss-p2-c${id}`));
  assert.equal((await stop('Not A Prefix')).status, 422);
});
