// A new agent's computer started before its first message (Rails'
// ComputerPrewarmJob, POST /v1/conversations/:id/computer/wake): the message
// that comes while it is still starting waits on that same start, and one that
// comes after a failed start tries again on the same machine. Never two
// starts at once, never a second machine. Against test/boxd-stand-in.mjs.
import assert from 'node:assert/strict';
import test from 'node:test';
import { readFile, symlink } from 'node:fs/promises';
import { join, dirname } from 'node:path';
import { localDaemon } from '@earendil-works/pi-env';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createRuntime } from '../runtime.mjs';
import { createServer } from '../server.mjs';
import { boxdStandIn } from './boxd-stand-in.mjs';
import { privateDir, eventually } from './processes.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const SHELL_TURN = () => [message(call('bash', { command: 'pwd > where.txt' }), { stopReason: 'toolUse' }), message('done')];

// A machine whose PATH has the packaged pi-env daemon, as the image's does.
async function daemonPath() {
  const dir = await privateDir('omakase-wake-daemon-');
  await symlink(localDaemon(), join(dir, 'pi-env'));
  return { PATH: `${dir}:${dirname(process.execPath)}:/usr/bin:/bin` };
}

// boxd-bridge.mjs reads these from the environment it inherits.
function useBoxd(t, api) {
  const saved = { BOXD_BASE_URL: process.env.BOXD_BASE_URL, BOXD_API_KEY: process.env.BOXD_API_KEY, SPRITES_IMAGE: process.env.SPRITES_IMAGE };
  Object.assign(process.env, { BOXD_BASE_URL: api.url, BOXD_API_KEY: api.token, SPRITES_IMAGE: api.image });
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

async function boxdRuntime(t, turn = SHELL_TURN()) {
  const api = await boxdStandIn({ machineEnv: await daemonPath() });
  useBoxd(t, api);
  const cwd = await privateDir('omakase-wake-runtime-'), logs = [];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), boxd: { token: api.token, image: api.image } }, {
    ...scriptedProvider(turn), authorize: async s => ({ ...s, allowed: true, cwd }), invoke: railsStandIn().invoke,
    log: line => logs.push(line), onComputerLog: text => logs.push(text), computerRetryMs: [] });
  t.after(async () => { await runtime.close(); await api.close(); });
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  return { api, runtime, id, logs };
}

const count = (api, prefix) => api.log.filter(entry => entry.startsWith(prefix)).length;

async function firstMessage(runtime, id, computer) {
  const sub = await runtime.submit(id, { ...scope, requestId: 'first', content: 'where are you?', definition: definition({ computer }) });
  return (await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status;
}

test('a boxd machine woken before the first message is the one that message works on: one start, one machine', async t => {
  const { api, runtime, id } = await boxdRuntime(t);
  const computer = { provider: 'boxd', name: 'ss-w1' }, name = `ss-w1-c${id}`;
  // Pending for its first lookups, as a first start pulling its image is: still starting when the message comes.
  api.firstStarts.set(name, 3);
  assert.deepEqual(await runtime.wakeComputer(id, { ...scope, computer }), { waking: true }, 'answered at once, the start going on');
  assert.equal(await firstMessage(runtime, id, computer), 'done');
  assert.equal(count(api, `createVm ${name}`), 1, api.log.join(', '));
  // Every wake puts the machine's web route behind a sign-in once (boxd-bridge.mjs, signedIn): one is one wake.
  assert.equal(count(api, 'setProxyAuth'), 1, `the message waited on the same wake: ${api.log.join(', ')}`);
  assert.deepEqual([...api.machines.keys()], [name], 'never a second machine');
  const home = api.machines.get(name).dir;
  assert.equal(await readFile(join(home, 'where.txt'), 'utf8'), `${home}\n`, 'its shell ran on the machine the prewarm started');
});

test('a prewarm that fails is logged and leaves nothing behind: the first message starts the same machine again', async t => {
  const { api, runtime, id, logs } = await boxdRuntime(t);
  const computer = { provider: 'boxd', name: 'ss-w2' }, name = `ss-w2-c${id}`;
  // boxd makes it, then can't set its route's sign-in just now: the wake fails, the machine is kept (boxd-bridge.test.mjs).
  api.proxyAuthRefused.add(name);
  assert.deepEqual(await runtime.wakeComputer(id, { ...scope, computer }), { waking: true });
  await eventually(() => logs.some(line => line.includes(`computer wake for conversation ${id} failed`)), 30000, () => logs.join(''));
  const prewarmAuthTries = count(api, 'setProxyAuth');
  api.proxyAuthRefused.delete(name);
  assert.equal(await firstMessage(runtime, id, computer), 'done', 'the failed prewarm marked no reason to stop its run');
  assert.ok(!(await runtime.snapshot(id, scope)).failure);
  assert.equal(count(api, 'createVm'), 1, `made once, by the prewarm: ${api.log.join(', ')}`);
  assert.ok(prewarmAuthTries >= 1, `the prewarm tried to set proxy auth before failing: ${api.log.join(', ')}`);
  assert.equal(count(api, 'setProxyAuth') - prewarmAuthTries, 1, `the first message woke the machine once: ${api.log.join(', ')}`);
  assert.deepEqual([...api.machines.keys()], [name], 'never a second machine');
});

test('a prewarm names a boxd or Sprite computer this sidecar offers, not held, in the conversation\'s own scope', async t => {
  const { api, runtime, id } = await boxdRuntime(t);
  const wake = (computer, more = {}) => runtime.wakeComputer(id, { ...scope, computer, ...more });
  await assert.rejects(wake({ provider: 'boxd', name: 'ss-w3', held: true }), { status: 422, category: 'invalid_computer' });
  await assert.rejects(wake({ provider: 'local' }), { status: 422, category: 'invalid_computer' });
  await assert.rejects(wake({ provider: 'boxd', name: 'Not A Name' }), { status: 422, category: 'invalid_computer' });
  await assert.rejects(wake(undefined), { status: 422, category: 'invalid_computer' });
  await assert.rejects(wake({ provider: 'sprites', name: 'ss-w3' }), { status: 422, category: 'computer_unavailable' }, 'no Sprites on this sidecar');
  await assert.rejects(wake({ provider: 'boxd', name: 'ss-w3' }, { workspaceId: 'two' }), { status: 404 });
  assert.deepEqual(api.log, [], 'nothing reached boxd for a refused prewarm');
});

test('Rails reaches the wake route with its bearer, as every other sidecar route', async t => {
  const api = await boxdStandIn({ machineEnv: await daemonPath() });
  useBoxd(t, api);
  const cwd = await privateDir('omakase-wake-route-');
  const app = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: 'sidecar-token-0123456789',
    railsToken: 'rails-token-0123456789', boxd: { token: api.token, image: api.image } }, {
    ...scriptedProvider([]), authorize: async s => ({ ...s, allowed: true, cwd }), invoke: railsStandIn().invoke, log: () => {}, onComputerLog: () => {} });
  const { port } = await app.listen(0);
  t.after(async () => { await app.close(); await api.close(); });
  const { id } = await app.runtime.create({ ...scope, requestId: 'create' });
  const wake = (headers = { authorization: 'Bearer sidecar-token-0123456789' }, computer = { provider: 'boxd', name: 'ss-w4' }) =>
    fetch(`http://127.0.0.1:${port}/v1/conversations/${id}/computer/wake`, { method: 'POST',
      headers: { 'content-type': 'application/json', ...headers }, body: JSON.stringify({ ...scope, computer }) });
  assert.equal((await wake({})).status, 401);
  assert.equal((await wake({ authorization: 'Bearer rails-token-0123456789' })).status, 401, 'never Rails\' own token');
  assert.deepEqual(api.log, [], 'nothing reached boxd unauthenticated');
  const held = await wake(undefined, { provider: 'boxd', name: 'ss-w4', held: true });
  assert.deepEqual([held.status, await held.json()], [422, { error: 'invalid_computer' }]);
  const woken = await wake();
  assert.deepEqual([woken.status, await woken.json()], [202, { waking: true }]);
  await eventually(() => count(api, `createVm ss-w4-c${id}`) === 1, 30000, () => api.log.join(', '));
});
