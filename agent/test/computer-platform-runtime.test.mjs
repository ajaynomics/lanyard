// The runtime picks each agent's machines by its computer's platform: a boxd
// agent's shell, lookup and removal go to boxd, and never to the Sprites
// platform or this machine. Against test/boxd-stand-in.mjs.
import assert from 'node:assert/strict';
import test from 'node:test';
import { readdir, readFile, symlink } from 'node:fs/promises';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { localDaemon } from '@earendil-works/pi-env';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createRuntime, ownToolNames } from '../runtime.mjs';
import { getCurrentTools } from '@earendil-works/pi-ai/utils/transcript';
import { createServer } from '../server.mjs';
import { boxdStandIn } from './boxd-stand-in.mjs';
import { privateDir, eventually } from './processes.mjs';
import { connect } from 'node:net';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };

// A machine whose PATH has the packaged pi-env daemon, as the image's does.
async function daemonPath() {
  const dir = await privateDir('omakase-boxd-daemon-');
  await symlink(localDaemon(), join(dir, 'pi-env'));
  return { PATH: `${dir}:${dirname(process.execPath)}:/usr/bin:/bin` };
}

async function boxdRuntime(t, config, turn = [message('done')], machineEnv = {}, computerRetryMs = [], standInOpts = {}) {
  const api = await boxdStandIn({ machineEnv, ...standInOpts });
  // boxd-bridge.mjs reads these from the environment it inherits.
  const saved = { BOXD_BASE_URL: process.env.BOXD_BASE_URL, BOXD_API_KEY: process.env.BOXD_API_KEY, SPRITES_IMAGE: process.env.SPRITES_IMAGE };
  Object.assign(process.env, { BOXD_BASE_URL: api.url, BOXD_API_KEY: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-boxd-runtime-'), logs = [];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), ...config(api) }, {
    ...scriptedProvider(turn), authorize: async s => ({ ...s, allowed: true, cwd }), invoke: railsStandIn().invoke,
    onComputerLog: text => logs.push(text), computerRetryMs });
  t.after(async () => {
    await runtime.close(); await api.close();
    for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value;
  });
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  return { api, cwd, runtime, id, logs };
}

test('a boxd agent\'s shell is on its own boxd machine, and nowhere on this machine', async t => {
  const { api, cwd, runtime, id } = await boxdRuntime(t, api => ({ boxd: { token: api.token, image: api.image } }),
    [message(call('bash', { command: 'pwd > where.txt' }), { stopReason: 'toolUse' }), message('done')], await daemonPath());
  assert.equal(runtime.offered.boxd, true);
  const sub = await runtime.submit(id, { ...scope, requestId: 'shell', content: 'where are you?',
    definition: definition({ computer: { provider: 'boxd', name: 'ss-b3' } }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  assert.ok(api.log.includes(`createVm ss-b3-c${id}`), `made on boxd: ${api.log.join(', ')}`);
  const home = api.machines.get(`ss-b3-c${id}`).dir;
  assert.equal(await readFile(join(home, 'where.txt'), 'utf8'), `${home}\n`, 'its shell ran in the machine\'s home, over the bridge');
  assert.deepEqual(await readdir(cwd).then(names => names.filter(name => name === String(id))), [], 'no folder for it here');
});

// Sprites try a missed boot again; boxd's bridge already waits as long as a first start takes.
test('a boxd wake that misses its bound fails the turn once, and is never tried again', async t => {
  // The bridges' clocks run 100 times faster, so their 90 s pass in about a second.
  const saved = { NODE_OPTIONS: process.env.NODE_OPTIONS, FAST_CLOCK_SCALE: process.env.FAST_CLOCK_SCALE };
  Object.assign(process.env, { NODE_OPTIONS: `--import ${fileURLToPath(new URL('fixtures/fast-clock.mjs', import.meta.url))}`, FAST_CLOCK_SCALE: '100' });
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
  const { api, runtime, id, logs } = await boxdRuntime(t, api => ({ boxd: { token: api.token, image: api.image }, limits: { maxRetries: 0 } }),
    [message('never')], {}, [1, 1]);
  await api.seed(`ss-b9-c${id}`, { status: 'pending', bootTimeMs: 1500 });
  const sub = await runtime.submit(id, { ...scope, requestId: 'stuck', content: 'hi', definition: definition({ computer: { provider: 'boxd', name: 'ss-b9' } }) });
  await (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
  assert.deepEqual((await runtime.snapshot(id, scope)).failure, { reason: 'computer_unavailable' });
  const said = logs.join('');
  assert.doesNotMatch(said, /trying again/);
  assert.equal(said.match(/boxd machine ss-b9-c[0-9]+ was still pending when its 90 s wait ended/g)?.length, 1, said);
  assert.ok(!api.log.some(call => call.startsWith('createVm')), api.log.join(', '));
});

test('a boxd machine is looked up and removed on boxd, and a Sprite still on Sprites', async t => {
  const { api, runtime, id } = await boxdRuntime(t, api => ({ boxd: { token: api.token, image: api.image } }));
  assert.equal((await runtime.computer(id, scope, 'ss-b6', 'boxd')).state, 'missing');
  assert.ok(api.log.includes(`getVm ss-b6-c${id}`), api.log.join(', '));
  await assert.rejects(runtime.computer(id, scope, 'ss-b6'), /computer_unavailable/, 'no Sprites on this sidecar');
  await assert.rejects(runtime.computer(id, scope, 'ss-b6', 'fly'), /invalid_computer/);
  assert.deepEqual(await runtime.removeComputer(id, scope, 'ss-b6', 'boxd'), { removed: true });
});

test('a boxd agent\'s command connector is refused by boxd\'s bridge, never run on this machine', async t => {
  const { runtime, id, logs } = await boxdRuntime(t, api => ({ execution: 'trusted-local-single-tenant', boxd: { token: api.token, image: api.image } }));
  const got = await runtime.connector(id, 'fixture', { ...scope, computer: { provider: 'boxd', name: 'ss-b7' },
    entry: { command: process.execPath, args: ['-e', 'process.exit(0)'], env: {}, cwd: null },
    message: { jsonrpc: '2.0', id: 'r1', method: 'tools/list', params: {} } });
  assert.equal(got.message.error?.message, 'exited', JSON.stringify(got));
  assert.match(logs.join(''), /boxd-bridge: command is not offered on boxd yet/);
});

test('without a boxd key there is no boxd machine to look up', async t => {
  const { runtime, id } = await boxdRuntime(t, () => ({}));
  assert.equal(runtime.offered.boxd, false);
  await assert.rejects(runtime.computer(id, scope, 'ss-b6', 'boxd'), /computer_unavailable/);
});

test('Rails\' platform reaches the lookup and removal routes', async t => {
  const api = await boxdStandIn();
  const saved = { BOXD_BASE_URL: process.env.BOXD_BASE_URL, BOXD_API_KEY: process.env.BOXD_API_KEY };
  Object.assign(process.env, { BOXD_BASE_URL: api.url, BOXD_API_KEY: api.token });
  const cwd = await privateDir('omakase-boxd-routes-');
  const app = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: 'sidecar-token-0123456789',
    railsToken: 'rails-token-0123456789', boxd: { token: api.token, image: api.image } }, {
    ...scriptedProvider([]), authorize: async s => ({ ...s, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {} });
  const { port } = await app.listen(0);
  t.after(async () => {
    await app.close(); await api.close();
    for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value;
  });
  const { id } = await app.runtime.create({ ...scope, requestId: 'create' });
  const route = method => fetch(`http://127.0.0.1:${port}/v1/conversations/${id}/computer?actorId=alice&workspaceId=one&computer=ss-b8&platform=boxd`,
    { method, headers: { authorization: 'Bearer sidecar-token-0123456789' } });
  assert.equal((await (await route('GET')).json()).state, 'missing');
  assert.equal((await route('DELETE')).status, 200);
  assert.deepEqual(api.log, ['listRegions', `getVm ss-b8-c${id}`, 'listRegions', `getVm ss-b8-c${id}`]);
});

// browser_upload runs through the machine's shell and its screen's browser, and
// the desktop acts on that screen, on a boxd machine as on a Sprite.
test('a boxd agent gets browser_upload and the desktop, and its helpers neither', async t => {
  const seen = {};
  const toolsOf = context => getCurrentTools(context.messages).map(tool => tool.name);
  const { runtime, id } = await boxdRuntime(t, api => ({ boxd: { token: api.token, image: api.image } }), [
    context => { seen.agent = toolsOf(context); return message(call('subagent', { task: 'Look.' }, { id: 'toolu_h' }), { stopReason: 'toolUse' }); },
    context => { seen.helper = toolsOf(context); return message('Looked.'); },
    message('Done.')], await daemonPath());
  const computer = { provider: 'boxd', name: 'ss-b5', notesFile: false };
  const sub = await runtime.submit(id, { ...scope, requestId: 'tools', content: 'hi', definition: definition({ capabilities: ['subagents'], computer }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  assert.deepEqual(ownToolNames({ computer }).slice(-2), ['desktop', 'browser_upload']);
  assert.ok(['browser_upload', 'visit_website', 'desktop'].every(name => seen.agent.includes(name)), JSON.stringify(seen.agent));
  assert.equal(seen.helper.includes('browser_upload') || seen.helper.includes('desktop'), false, JSON.stringify(seen.helper));
});


// A raw websocket upgrade, as Rails sends it: what came back once its head arrived or the socket closed.
function upgrade(port, path) {
  return new Promise(resolve => {
    const socket = connect(port, '127.0.0.1', () => socket.write(`GET ${path} HTTP/1.1\r\nHost: sidecar.local\r\n` +
      'Authorization: Bearer sidecar-token-0123456789\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'));
    let got = '';
    const done = () => { socket.destroy(); resolve(got); };
    socket.on('data', data => { got += data; if (got.includes('\r\n\r\n')) done(); });
    socket.on('close', done);
    socket.on('error', () => {});
  });
}

test('a boxd agent\'s screen is opened on boxd; another platform, or one named for a retained screen, is refused', async t => {
  const api = await boxdStandIn();
  const saved = { BOXD_BASE_URL: process.env.BOXD_BASE_URL, BOXD_API_KEY: process.env.BOXD_API_KEY, SPRITES_IMAGE: process.env.SPRITES_IMAGE };
  Object.assign(process.env, { BOXD_BASE_URL: api.url, BOXD_API_KEY: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-boxd-screen-');
  const app = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: 'sidecar-token-0123456789',
    railsToken: 'rails-token-0123456789', boxd: { token: api.token, image: api.image } }, {
    ...scriptedProvider([]), authorize: async s => ({ ...s, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {} });
  const { port } = await app.listen(0);
  t.after(async () => {
    await app.close(); await api.close();
    for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value;
  });
  const { id } = await app.runtime.create({ ...scope, requestId: 'create' });
  const path = `/v1/conversations/${id}/screen?actorId=alice&workspaceId=one`;
  assert.match(await upgrade(port, `${path}&computer=ss-b4&platform=fly`), /^HTTP\/1.1 422/);
  assert.match(await upgrade(port, `${path}&platform=boxd`), /^HTTP\/1.1 422/, 'a retained screen is always a Sprite');
  assert.deepEqual(api.log, [], 'nothing reached boxd for a refused screen');
  // boxd's bridge pipes no screen until it offers one (boxd-bridge.mjs); the sidecar refuses nothing.
  assert.doesNotMatch(await upgrade(port, `${path}&computer=ss-b4&platform=boxd`), /^HTTP\/1.1 [45]/);
  assert.ok(await eventually(() => api.log.some(call => call.endsWith(` ss-b4-c${id}`))), `woken on boxd: ${api.log.join(', ')}`);
});

test('runtime.screen reaches a boxd machine on boxd, and refuses a platform it does not know', async t => {
  const { api, runtime, id } = await boxdRuntime(t, api => ({ boxd: { token: api.token, image: api.image } }));
  await assert.rejects(runtime.screen(id, scope, 'ss-b2', undefined, undefined, undefined, false, undefined, 'fly'), /invalid_computer/);
  await assert.rejects(runtime.screen(id, scope, 'ss-b2'), /computer_unavailable/, 'no Sprites on this sidecar');
  const pipe = await runtime.screen(id, scope, 'ss-b2', undefined, undefined, undefined, false, undefined, 'boxd');
  t.after(() => pipe.kill());
  assert.ok(api.log.some(call => call.endsWith(` ss-b2-c${id}`)), `woken on boxd: ${api.log.join(', ')}`);
});

test('a turn refuses a non-isolated boxd machine without starting, deleting, replacing, or retrying it', async t => {
  const { api, runtime, id, logs } = await boxdRuntime(t, api => ({ boxd: { token: api.token, image: api.image }, limits: { maxRetries: 0 } }),
    [message('never')], await daemonPath(), [1, 1]);
  const name = `ss-b9-c${id}`;
  await api.seed(name, { status: 'stopped', bootTimeMs: 1500, isolated: false });
  const sub = await runtime.submit(id, { ...scope, requestId: 'unisolated', content: 'hi',
    definition: definition({ computer: { provider: 'boxd', name: 'ss-b9' } }) });
  await (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
  assert.deepEqual((await runtime.snapshot(id, scope)).failure, { reason: 'computer_unavailable' });
  const said = logs.join('');
  assert.doesNotMatch(said, /trying again/);
  assert.equal(said.match(new RegExp(`boxd machine ${name} is not isolated`, 'g'))?.length, 1, said);
  assert.equal(api.log.filter(call => call === `getVm ${name}`).length, 1, api.log.join(', '));
  assert.equal(api.machines.get(name).status, 'stopped', 'never started');
  assert.ok(api.machines.has(name), 'never deleted');
  assert.ok(!api.log.some(call => /^(startVm|resumeVm|wakeVm|createVm|destroyVm|exec) /.test(call)), api.log.join(', '));
});

test('a turn whose newly created boxd machine has a public default route deletes it once and does not loop', async t => {
  const { api, runtime, id, logs } = await boxdRuntime(t, api => ({ boxd: { token: api.token, image: api.image }, limits: { maxRetries: 0 } }),
    [message('never')], await daemonPath(), [1, 1], { proxyAuthDefault: true, defaultProxyPublic: true });
  const name = `ss-b9-c${id}`;
  const sub = await runtime.submit(id, { ...scope, requestId: 'public-route', content: 'hi',
    definition: definition({ computer: { provider: 'boxd', name: 'ss-b9' } }) });
  await (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
  assert.deepEqual((await runtime.snapshot(id, scope)).failure, { reason: 'computer_unavailable' });
  const said = logs.join('');
  assert.doesNotMatch(said, /trying again/);
  assert.match(said, new RegExp(`boxd machine ${name}'s default web route did not confirm a boxd sign-in at creation`));
  assert.equal(api.machines.has(name), false, 'newly created public machine deleted');
  assert.equal(api.log.filter(call => call === `createVm ${name}`).length, 1, 'created once, no loop');
  assert.equal(api.log.filter(call => call === `destroyVm ${name}`).length, 1, 'deleted once, no loop');
});
