// Settled human-wait requests must not accumulate in App.requests: App is a
// conversation-scoped 'latest' doc rewritten on every commit, so keeping every
// settled wait forever grows every subsequent App revision without bound.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx, createRuntime } from '../runtime.mjs';
import { App } from '../state.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir, eventually } from './processes.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };

async function fixture(t, responses, { invoke, limits } = {}) {
  const cwd = await privateDir('omakase-settled-requests-');
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), ...(limits ? { limits } : {}) }, {
    ...scriptedProvider(responses),
    authorize: async requested => ({ ...requested, allowed: true, cwd }),
    invoke: invoke ?? rails.invoke,
  });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const wait = async sub => (await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status;
  return { id, rails, runtime, wait };
}

test('N settled requests leave App.requests empty and duplicate late wakes do not leak early entries', async t => {
  const N = 10;
  const responses = [];
  for (let i = 0; i < N; i++) {
    responses.push(message(call('ask', { question: `Question ${i}?` }), { stopReason: 'toolUse' }));
    responses.push(message(`Answer ${i}`));
  }
  const f = await fixture(t, responses);
  const keys = [];

  for (let i = 0; i < N; i++) {
    const sub = await f.runtime.submit(f.id, { ...scope, requestId: `req-${i}`, content: `ask ${i}`, definition: definition() });
    const key = await eventually(async () => (await f.runtime.snapshot(f.id, scope)).pendingInputs[0]?.id.replace(/^person:/, ''));
    keys.push(key);
    f.rails.decide(key, { selections: [`choice-${i}`] });
    await f.runtime.wake(f.id, { ...scope, key });
    assert.equal(await f.wait(sub), 'done');
  }

  const afterSettle = (await f.runtime.harness.snapshot(App, f.id, ctx)).requests;
  assert.deepEqual(afterSettle, {}, `expected App.requests to be empty after ${N} settled waits, got ${Object.keys(afterSettle).length}`);

  // Late / duplicate doorbells after the tool calls ended must not leave phantom early entries.
  for (const key of keys.slice(0, 3)) {
    assert.deepEqual(await f.runtime.wake(f.id, { ...scope, key }), { rung: true });
  }
  const afterLateWakes = (await f.runtime.harness.snapshot(App, f.id, ctx)).requests;
  assert.deepEqual(afterLateWakes, {}, `late wakes left entries in App.requests: ${Object.keys(afterLateWakes).join(', ')}`);
});

test('an early ring before personWait records the wait still wakes immediately and is removed on settle', async t => {
  let answered = false;
  let earlyRung = false;
  let f;
  const invoke = async invocation => {
    const key = `${invocation.taskId}:${invocation.callId}`;
    if (answered) return { status: 'done', result: { selections: ['yes'] }, isError: false };
    if (!earlyRung) {
      earlyRung = true;
      answered = true;
      // Ring before returning 'waiting', so wake arrives before personWait commits.
      await f.runtime.wake(f.id, { ...scope, key });
    }
    return { status: 'waiting', key, expiresAt: new Date(Date.now() + 600_000).toISOString() };
  };
  f = await fixture(t, [message(call('ask', { question: 'Early?' }), { stopReason: 'toolUse' }), message('done')],
    { invoke, limits: { recheckMs: 60_000 } });

  const sub = await f.runtime.submit(f.id, { ...scope, requestId: 'early-ring', content: 'go', definition: definition() });
  assert.equal(await f.wait(sub), 'done');
  assert.deepEqual((await f.runtime.harness.snapshot(App, f.id, ctx)).requests, {});
});

test('settling prunes legacy settled and expired early entries, and wake removes an ended call wait', async t => {
  const f = await fixture(t, [message(call('ask', { question: 'Once?' }), { stopReason: 'toolUse' }), message('done')]);
  await f.runtime.harness.commit(async tx => {
    const app = await tx.doc(App, f.id);
    app.requests['person:999:legacy'] = { id: 'person:999:legacy', kind: 'person', key: '999:legacy',
      actorId: app.actorId, workspaceId: app.workspaceId, status: 'settled', rings: 1, expiresAt: Date.now() + 60_000 };
    app.requests['person:998:expired'] = { id: 'person:998:expired', kind: 'person', key: '998:expired',
      actorId: app.actorId, workspaceId: app.workspaceId, status: 'pending', rings: 1, early: true, expiresAt: Date.now() - 1000 };
  }, ctx);

  const sub = await f.runtime.submit(f.id, { ...scope, requestId: 'prune', content: 'go', definition: definition() });
  const key = await eventually(async () => (await f.runtime.snapshot(f.id, scope)).pendingInputs[0]?.id.replace(/^person:/, ''));
  f.rails.decide(key, { selections: ['ok'] });
  await f.runtime.wake(f.id, { ...scope, key });
  assert.equal(await f.wait(sub), 'done');
  assert.deepEqual((await f.runtime.harness.snapshot(App, f.id, ctx)).requests, {});

  // A pending wait left for an already-ended task is removed (not kept as settled) when rung.
  const { taskId, callId } = f.rails.calls[0];
  const endedKey = `${taskId}:${callId}`;
  await f.runtime.harness.commit(async tx => {
    const app = await tx.doc(App, f.id);
    app.requests[`person:${endedKey}`] = { id: `person:${endedKey}`, kind: 'person', key: endedKey, taskId, callId,
      actorId: app.actorId, workspaceId: app.workspaceId, status: 'pending', rings: 0, expiresAt: Date.now() + 60_000 };
  }, ctx);
  await f.runtime.wake(f.id, { ...scope, key: endedKey });
  assert.deepEqual((await f.runtime.harness.snapshot(App, f.id, ctx)).requests, {});
});
