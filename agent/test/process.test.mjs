import assert from 'node:assert/strict';
import test from 'node:test';
import { once } from 'node:events';
import { mkdtemp, access, readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { launch, client, eventually, privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';
import { fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { definition, LOCAL_COMPUTER } from './rails-stand-in.mjs';
const query = '?actorId=alice&workspaceId=one';
async function setup() {
  const cwd = await privateDir('omakase-process-');
  return { cwd, storePath: join(cwd, 'state.sqlite'), sidecarToken: 'synthetic-sidecar-token-123', railsToken: 'synthetic-rails-token-456', responses: [message('hello')] };
}

test('A24 real processes: overlap refused, independent store, kernel crash release', async t => {
  const config = await setup();
  const owner = await launch(config, config.cwd, '-owner'); t.after(() => owner.stop());
  assert.equal(owner.readiness.ready, true);
  const second = await launch(config, config.cwd, '-second'); t.after(() => second.stop());
  assert.deepEqual(second.readiness, { ready: false, reason: 'store_already_owned' });
  const independent = await launch({ ...config, storePath: join(config.cwd, 'independent.sqlite') }, config.cwd, '-independent');
  t.after(() => independent.stop());
  assert.equal(independent.readiness.ready, true);
  await owner.stop('SIGKILL');
  const recovered = await launch(config, config.cwd, '-recovered'); t.after(() => recovered.stop());
  assert.equal(recovered.readiness.ready, true);
});

test('A10 real SIGKILL while a call waits for a person: the wait reattaches and the doorbell finishes the run', async t => {
  const config = await setup();
  config.responses = [message(call('ask', { question: 'Which?' }), { stopReason: 'toolUse' }), message('answered')];
  const owner = await launch(config, config.cwd, '-ask'); t.after(() => owner.stop());
  const api = client(owner, config);
  const { body: conversation } = await api('/v1/conversations', { requestId: 'create' });
  const path = `/v1/conversations/${conversation.id}`;
  const { body: sub } = await api(`${path}/submissions`, { requestId: 'ask', content: 'ask', definition: definition() });
  const before = await eventually(async () => {
    const snapshot = (await api(path + query)).body;
    return snapshot.pendingInputs?.[0] && snapshot;
  });
  const request = before.pendingInputs[0];
  await owner.stop('SIGKILL');
  const recovered = await launch({ ...config, responses: [message('answered')] }, config.cwd, '-resumed'); t.after(() => recovered.stop());
  const resumed = client(recovered, config);
  const after = (await resumed(path + query)).body;
  assert.deepEqual(after.pendingInputs.map(r => r.id), [request.id]);
  const asked = (await readFile(join(config.cwd, 'invocations.jsonl'), 'utf8')).trim().split('\n').map(line => JSON.parse(line));
  const key = `${asked[0].taskId}:${asked[0].callId}`;
  await writeFile(join(config.cwd, 'decisions.jsonl'), JSON.stringify({ key, result: { selections: ['two'] } }) + '\n');
  assert.equal((await resumed(`${path}/wakes`, { key })).status, 200);
  const final = await eventually(async () => {
    const snapshot = (await resumed(path + query)).body; return snapshot.status === 'done' && snapshot;
  });
  assert.ok(sub.id);
  const { entries } = (await resumed(`${path}/entries${query}`)).body;
  assert.ok(entries.some(e => e.content === 'answered'));
  assert.equal('state' in final || 'inspection' in final || 'submission' in final || 'entries' in final, false);
  assert.equal(entries.filter(e => e.role === 'toolResult').length, 1);
  assert.equal(final.pendingInputs.length, 0);
});

test('Stop recovery after a real crash drains the parked queue once without another user or model input', async t => {
  const config = await setup();
  const owner = await launch({ ...config, crashWhenStopSettles: true,
    responses: [message(call('ask', { question: 'Wait here?' }), { stopReason: 'toolUse' })] }, config.cwd, '-stop');
  t.after(() => owner.stop());
  const api = client(owner, config);
  const { body: { id } } = await api('/v1/conversations', { requestId: 'create' });
  const path = `/v1/conversations/${id}`;
  const submit = (requestId, content, options) => api(`${path}/submissions`, { requestId, content, ...options });
  await submit('first', 'The stopped turn', { definition: definition() });
  await eventually(async () => (await api(path + query)).body.pendingInputs?.[0]);
  for (const [requestId, content] of [['old-1', 'First queued'], ['old-2', 'Second queued']]) {
    const { body } = await submit(requestId, content, { whenBusy: 'followUp', fromPerson: true });
    assert.equal(body.status, 'queued');
  }
  const exit = once(owner.child, 'exit');
  const stop = api(`${path}/cancellations`, { requestId: 'stop', preserveQueue: true });
  const [, [, signal]] = await Promise.all([assert.rejects(stop, /fetch failed/), exit]);
  assert.equal(signal, 'SIGKILL');

  const denied = await launch({ ...config, members: {}, responses: [] }, config.cwd, '-denied-stop');
  t.after(() => denied.stop());
  assert.equal(denied.readiness.ready, true);
  const parked = (await client(denied, config)(path + query)).body;
  assert.deepEqual(parked.queued.map(item => item.text), ['First queued', 'Second queued']);
  assert.equal((await denied.stats()).modelCalls, 0);
  await denied.stop();

  const recordContexts = join(config.cwd, 'recovery-model.jsonl');
  const recovered = await launch({ ...config, recordContexts, responses: [message('Both queued words handled.')] }, config.cwd, '-recovered-stop');
  t.after(() => recovered.stop());
  assert.equal(recovered.readiness.ready, true);
  const read = client(recovered, config);
  const snapshot = async () => (await read(path + query)).body;
  const settled = await waitFor(async () => {
    const state = await snapshot();
    return state.status === 'done' && state;
  }, 8000, 'recovered conversation did not finish draining queued messages after crash', 10);
  assert.deepEqual([settled.status, settled.queued.length, settled.failure], ['done', 0, null]);
  const expected = ['The stopped turn', 'First queued', 'Second queued'];
  const { entries } = (await read(`${path}/entries${query}`)).body;
  assert.deepEqual(entries.filter(entry => entry.role === 'user').map(entry => entry.content), expected);
  assert.equal(entries.filter(entry => entry.content === 'Both queued words handled.').length, 1);
  const model = (await readFile(recordContexts, 'utf8')).trim().split('\n').map(line => JSON.parse(line));
  assert.equal(model.length, 1);
  assert.deepEqual(model[0].messages.filter(entry => entry.role === 'user').map(entry => entry.content.replace(/ Now \d{2}:\d{2}Z\.\]/, ']')),
    [expected[0], `[2 new messages, in order: 2 from the person you work for.]\n\n${expected[1]}`, expected[2]]);
  assert.match(model[0].messages.filter(entry => entry.role === 'user')[1].content, /^\[2 new messages, [^\]]* Now \d{2}:\d{2}Z\.\]/);

  await recovered.stop();
  const again = await launch({ ...config, responses: [] }, config.cwd, '-reopened-stop');
  t.after(() => again.stop());
  assert.equal(again.readiness.ready, true);
  const after = (await client(again, config)(path + query)).body;
  assert.deepEqual([after.status, after.queued], ['done', []]);
  assert.equal((await again.stats()).modelCalls, 0);
});

test('A06 unsafe native bash interrupted by SIGKILL is not replayed', async t => {
  const config = { ...await setup(), execution: 'trusted-local-single-tenant' };
  config.responses = [message(call('bash', { command: 'printf once >> count; printf "%s" "$$" > shell.pid; touch started; sleep 30' }), { stopReason: 'toolUse' }), message('recovered')];
  const owner = await launch(config, config.cwd, '-unsafe'); t.after(() => owner.stop());
  const api = client(owner, config);
  const { body: conversation } = await api('/v1/conversations', { requestId: 'create' });
  const path = `/v1/conversations/${conversation.id}`;
  const home = join(config.cwd, String(conversation.id));
  await api(`${path}/submissions`, { requestId: 'unsafe', content: 'unsafe fixture', definition: definition({ computer: LOCAL_COMPUTER }) });
  await eventually(async () => {
    try { await access(join(home, 'started')); return true; }
    catch (error) { if (error.code === 'ENOENT') return false; throw error; }
  });
  const shellPid = Number(await readFile(join(home, 'shell.pid'), 'utf8'));
  t.after(() => { try { process.kill(-shellPid, 'SIGKILL'); } catch (error) { if (error.code !== 'ESRCH') throw error; } });
  await owner.stop('SIGKILL');
  const resumed = await launch({ ...config, responses: [message('recovered')] }, config.cwd, '-unsafe-resume'); t.after(() => resumed.stop());
  const resumedApi = client(resumed, config);
  const final = await eventually(async () => { const s = (await resumedApi(path + query)).body; return s.status === 'done' && s; });
  assert.equal(await readFile(join(home, 'count'), 'utf8'), 'once');
  const inspection = await resumed.inspect(conversation.id);
  assert.match(JSON.stringify(inspection.entries.filter(e => e.kind === 'pi.tool-result')), /interrupted/i);
});

test('A04 default production mode: no file/shell tools reach the model over the real process', async t => {
  const config = await setup();
  config.responses = [message(call('bash', { command: 'touch escaped' }), { stopReason: 'toolUse' }), message('refused')];
  const owner = await launch(config, config.cwd, '-default'); t.after(() => owner.stop());
  const api = client(owner, config);
  const { body: conversation } = await api('/v1/conversations', { requestId: 'create' });
  const path = `/v1/conversations/${conversation.id}`;
  await api(`${path}/submissions`, { requestId: 'escape', content: 'try a shell' });
  await eventually(async () => ['done', 'error'].includes((await api(path + query)).body.status));
  const result = (await api(`${path}/entries${query}`)).body.entries.find(e => e.role === 'toolResult');
  assert.equal(result.isError, true);
  await assert.rejects(access(join(config.cwd, 'escaped')));
});

test('process-entry installs its message and SIGTERM handlers before announcing ready', async t => {
  const config = await setup();
  // Deliver a real SIGTERM and check the IPC message listener at the exact
  // moment process-entry calls process.send({ type: 'ready', ... }).
  const hook = `const send = process.send; process.send = function (m, ...r) {
    if (m?.type === 'ready') {
      m = { ...m, hasMessageHandler: process.listenerCount('message') > 0 };
      process.kill(process.pid, 'SIGTERM');
    }
    return send.call(this, m, ...r);
  };`;
  const owner = await launch(config, config.cwd, '-ready-sigterm', {
    env: { NODE_OPTIONS: `--import=data:text/javascript,${encodeURIComponent(hook)}` }
  });
  t.after(() => owner.stop('SIGKILL'));
  assert.equal(owner.hasMessageHandler, true, 'message handler was installed before ready');
  const [code, signal] = owner.child.exitCode !== null || owner.child.signalCode !== null
    ? [owner.child.exitCode, owner.child.signalCode]
    : await once(owner.child, 'exit');
  assert.deepEqual([code, signal], [0, null], 'SIGTERM at ready ran the clean shutdown handler');
});
