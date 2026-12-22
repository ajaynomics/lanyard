import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtemp, mkdir, writeFile, readFile, rm, symlink } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { obj, num, str } from '@earendil-works/pi-schema';
import { defineExtension, defineTool, defineTask } from '@earendil-works/pi-durable';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createRuntime, shellIsolationAvailable, liveTaskGraph } from '../runtime.mjs';
import { App } from '../state.mjs';
import { railsStandIn, definition, LOCAL_COMPUTER } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { eventually, privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';
const scope = { actorId: 'alice', workspaceId: 'one' };
async function setup(t, responses, config = {}, deps = {}) {
  const cwd = await privateDir('omakase-advanced-');
  const provider = scriptedProvider(responses);
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), ...config }, { ...provider,
    authorize: async requested => ({ ...requested, allowed: requested.actorId === 'alice' && requested.workspaceId === 'one', cwd }),
    invoke: rails.invoke, ...deps });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const run = async (requestId = 'request', agentDefinition) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content: 'manufactured fixture', ...(agentDefinition ? { definition: agentDefinition } : {}) });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };
  return { cwd, runtime, id, provider, run, rails };
}


test('A21 cancellation releases human waits, persists and retry does not cancel newly admitted work', async t => {
  const f = await setup(t, [message(call('ask', { question: 'Q' }), { stopReason: 'toolUse' }), message('new work')]);
  const pending = f.run('request', definition());
  await eventually(async () => (await f.runtime.snapshot(f.id, scope)).pendingInputs[0]);
  await assert.rejects(f.runtime.cancel(f.id, { ...scope, actorId: 'bob', requestId: 'cancel' }), /not_found/);
  await f.runtime.cancel(f.id, { ...scope, requestId: 'cancel' });
  assert.equal((await pending).status, 'unanswered');
  assert.equal((await f.runtime.snapshot(f.id, scope)).pendingInputs.length, 0);
  const second = f.run('new');
  await f.runtime.cancel(f.id, { ...scope, requestId: 'cancel' });
  assert.equal((await second).status, 'done');
});

test('Stop runs an already queued follow-up without a new delivery', async t => {
  const f = await setup(t, [message(call('ask', { question: 'Wait here?' }), { stopReason: 'toolUse' }), message('Follow-up completed.')]);
  const submit = (requestId, content, extra) => f.runtime.submit(f.id, { ...scope, requestId, content, ...extra });
  const active = await submit('active', 'First turn', { definition: definition() });
  await eventually(async () => (await f.runtime.snapshot(f.id, scope)).pendingInputs[0]);
  const follow = await submit('follow', 'Already queued', { whenBusy: 'followUp', fromPerson: true });
  assert.equal(follow.status, 'queued');
  assert.equal(f.provider.faux.state.callCount, 1);

  assert.deepEqual(await f.runtime.cancel(f.id, { ...scope, requestId: 'stop-active', preserveQueue: true }), { cancelled: true });
  const stopped = await (await f.runtime.harness.submission(active.id, ctx)).status(ctx);
  assert.deepEqual([stopped.status, stopped.reason], ['unanswered', 'aborted']);

  // Read status without a new submission or a wait that asks Durable to resume work.
  const queued = await f.runtime.harness.submission(follow.id, ctx);
  const finished = await waitFor(async () => {
    const result = await queued.status(ctx);
    return ['done', 'unanswered'].includes(result.status) && result;
  }, 8000, 'queued follow-up did not finish after Stop without a new delivery', 10);
  assert.equal(finished.status, 'done', 'the queued input must finish without any new delivery');
  assert.equal(f.provider.faux.state.callCount, 2);
  const { entries } = await f.runtime.entries(f.id, scope);
  assert.ok(entries.some(entry => entry.role === 'assistant' && entry.content === 'Follow-up completed.'));
});

// #810 as a person meets it: a long reply streams, they send B (Enter steers;
// Queue makes it a follow-up), then press Stop. B is the next reply either way.
for (const whenBusy of ['steer', 'followUp']) {
  test(`Stop takes a waiting ${whenBusy} in as the next reply while a reply streams`, async t => {
    const streaming = scriptedProvider([message('word '.repeat(400)), message('B answered.')], { tokensPerSecond: 50 });
    const f = await setup(t, [], {}, streaming);
    const submit = (requestId, content, extra) => f.runtime.submit(f.id, { ...scope, requestId, content, ...extra });
    const a = await submit('a', 'A, long', { definition: definition() });
    await eventually(async () => (await f.runtime.snapshot(f.id, scope)).status === 'running');
    const b = await submit('b', 'B, sent while A streams', { whenBusy, fromPerson: true });
    assert.equal(b.status, 'queued');
    assert.deepEqual((await f.runtime.snapshot(f.id, scope)).queued.map(item => [item.mode, item.text]), [[whenBusy, 'B, sent while A streams']]);

    assert.deepEqual(await f.runtime.cancel(f.id, { ...scope, requestId: 'stop', preserveQueue: true }), { cancelled: true });
    const stopped = await (await f.runtime.harness.submission(a.id, ctx)).status(ctx);
    assert.deepEqual([stopped.status, stopped.reason], ['unanswered', 'aborted']);

    // Read status only: a wait or a new send would start work Stop should have started.
    const queued = await f.runtime.harness.submission(b.id, ctx);
    const finished = await waitFor(async () => {
      const result = await queued.status(ctx);
      return ['done', 'unanswered'].includes(result.status) && result;
    }, 8000, `waiting ${whenBusy} did not finish after Stop`, 10);
    assert.equal(finished.status, 'done', `the waiting ${whenBusy} must run after Stop, not stay parked`);
    assert.equal(streaming.faux.state.callCount, 2);
    assert.deepEqual((await f.runtime.snapshot(f.id, scope)).queued, []);
    const { entries } = await f.runtime.entries(f.id, scope);
    assert.deepEqual(entries.filter(entry => entry.role === 'user').map(entry => entry.content), ['A, long', 'B, sent while A streams']);
    assert.equal(entries.at(-1).content, 'B answered.');
  });
}

test('continueAfterStop stays quiet on 403 or paused, and reports transport or 5xx failures through logError', async t => {
  for (const scenario of [
    { name: '403', fail: () => { throw Object.assign(new Error('rails_callback_failed'), { status: 403 }); }, expectReport: false },
    { name: 'paused', fail: requested => ({ ...requested, allowed: false, paused: true }), expectReport: false },
    { name: '503', fail: () => { throw Object.assign(new Error('rails_callback_failed'), { status: 503 }); }, expectReport: true },
    { name: 'transport', fail: () => { throw new TypeError('fetch failed'); }, expectReport: true }
  ]) {
    const reported = [];
    let afterStop = false;
    const cwd = await privateDir('omakase-stop-');
    const f = await setup(t, [message(call('ask', { question: 'Wait here?' }), { stopReason: 'toolUse' }), message('Should not run')], {}, {
      logError: (line, opts) => reported.push({ line, category: opts?.category }),
      authorize: async requested => {
        if (afterStop) return scenario.fail(requested);
        return { ...requested, allowed: true, cwd };
      }
    });
    const submit = (requestId, content, extra) => f.runtime.submit(f.id, { ...scope, requestId, content, ...extra });
    await submit('active', 'First turn', { definition: definition() });
    await eventually(async () => (await f.runtime.snapshot(f.id, scope)).pendingInputs[0]);
    const follow = await submit('follow', 'Queued after stop', { whenBusy: 'followUp', fromPerson: true });
    assert.equal(follow.status, 'queued');

    afterStop = true;
    await f.runtime.cancel(f.id, { ...scope, requestId: `stop-${scenario.name}`, preserveQueue: true });
    if (scenario.expectReport) {
      assert.equal(reported.length, 1, `${scenario.name}: ${JSON.stringify(reported)}`);
      assert.equal(reported[0].category, 'continue_after_stop_failed', scenario.name);
    } else {
      assert.equal(reported.length, 0, `${scenario.name}: ${JSON.stringify(reported)}`);
    }
  }
});

// A background task that runs until it is aborted, created by a tool the way any
// extension could: conversation-owned and excluded from ordinary aborts.
const Background = defineTask({ name: 'fixture.background', version: 1, initial: () => ({ phase: 'run' }),
  abort: (_task, rt, c) => rt.commit(() => ({ status: 'terminal', outcome: { status: 'aborted' } }), c),
  phases: { run: (_task, _rt, c) => new Promise((_resolve, reject) => {
    c.abortSignal?.addEventListener('abort', () => reject(new Error('aborted')), { once: true });
  }) } });
const spawner = defineExtension({ name: 'fixture.spawner', tasks: [Background], tools: [defineTool({
  name: 'fx_background', description: 'Start background work', parameters: obj({}), replay: 'safe',
  execute: async (_args, api, c) => {
    const id = await api.commit(tx => tx.createTask(Background, {}, { ownership: { kind: 'conversation' }, conversationId: api.conversationId, background: true }), c);
    return { output: [{ type: 'text', text: `started ${id}` }] };
  } })] });

test('A15/A21 cancellation settles the owned tree: background task and a human wait; stays cancelled on reopen', async t => {
  const f = await setup(t, [message(call('fx_background', {}), { stopReason: 'toolUse' }),
    message(call('ask', { question: 'Q' }), { stopReason: 'toolUse' })],
  {}, { extensions: [spawner] });
  const pending = f.run('request', definition());
  await eventually(async () => Object.values((await f.runtime.harness.snapshot(App, f.id, ctx))?.requests ?? {}).some(r => r.status === 'pending'));
  const live = async () => Object.values((await liveTaskGraph(f.runtime.harness, ctx)).tasks);
  const before = await live();
  assert.ok(before.some(n => n.kind === 'fixture.background' && n.background));
  const stop = { ...scope, requestId: 'cancel-tree', preserveQueue: true };
  await f.runtime.cancel(f.id, stop);
  assert.equal((await pending).status, 'unanswered');
  assert.deepEqual(await live(), []);
  for (const node of before) assert.equal((await f.runtime.harness.getTask(node.id, ctx)).state.status, 'terminal');
  const doc = await f.runtime.harness.snapshot(App, f.id, ctx);
  assert.ok(Object.values(doc.requests).every(r => r.status === 'cancelled'));
  // Idempotent retry, then reopen: nothing restarts.
  await f.runtime.cancel(f.id, stop);
  await f.runtime.close();
  const reopened = await createRuntime({ storePath: join(f.cwd, 'state.sqlite') }, { ...scriptedProvider([]),
    authorize: async requested => ({ ...requested, allowed: true, cwd: f.cwd }), invoke: async () => ({ status: 'done', result: {} }), extensions: [spawner] });
  t.after(() => reopened.close());
  assert.deepEqual(Object.keys((await liveTaskGraph(reopened.harness, ctx)).tasks), []);
  assert.equal((await reopened.snapshot(f.id, scope)).status, 'cancelled');
});

test('A05 a file named as an image that is not a decodable image fails clearly instead of reading as text', async t => {
  const f = await setup(t, [message(call('read', { path: 'fake.png' }), { stopReason: 'toolUse' }), message('done')], { execution: 'trusted-local-single-tenant' });
  await mkdir(join(f.cwd, String(f.id)), { recursive: true });
  await writeFile(join(f.cwd, String(f.id), 'fake.png'), 'not really a png');
  assert.equal((await f.run('request', definition({ computer: LOCAL_COMPUTER }))).status, 'done');
  const result = (await f.runtime.entries(f.id, scope)).entries.find(e => e.role === 'toolResult');
  assert.equal(result.isError, true);
  assert.match(result.content, /not a supported image/);
});

test('A22 usage counts each model row once and never presents an unavailable price as a bill', async t => {
  const f = await setup(t, [message('one'), message('two')]);
  await f.run('first'); await f.run('second');
  const usage = (await f.runtime.snapshot(f.id, scope)).usage;
  assert.ok(usage.totalTokens > 0);
  assert.deepEqual(usage.cost, { estimatedTotal: null, basis: 'price_unavailable' });
  assert.deepEqual((await f.runtime.snapshot(f.id, scope)).usage, usage);
});

test('A27 isolated shell network: a tool shell has no route off the host, or readiness fails closed', async t => {
  const config = { execution: 'trusted-local-single-tenant', shellNetwork: 'isolated' };
  if (!shellIsolationAvailable()) {
    const cwd = await privateDir('omakase-isolation-');
    await assert.rejects(createRuntime({ storePath: join(cwd, 'state.sqlite'), ...config }, { ...scriptedProvider([]),
      authorize: async () => ({}), invoke: async () => ({ status: 'done', result: {} }) }), /shell_isolation_unavailable/);
    return;
  }
  const f = await setup(t, [message(call('bash', { command: '(exec 3<>/dev/tcp/192.0.2.1/80) 2>&1 && echo CONNECTED || echo BLOCKED' }), { stopReason: 'toolUse' }), message('done')], config);
  assert.equal((await f.run('request', definition({ computer: LOCAL_COMPUTER }))).status, 'done');
  const result = (await f.runtime.entries(f.id, scope)).entries.find(e => e.role === 'toolResult');
  assert.match(result.content, /BLOCKED/);
  assert.doesNotMatch(result.content, /CONNECTED/);
});
