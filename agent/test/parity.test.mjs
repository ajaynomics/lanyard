// Pi 1.5.0 parity: native compaction, bounded provider retries and run failures
// surfaced to Rails. Scripted model and local fixtures only.
import assert from 'node:assert/strict';
import test from 'node:test';
import { DatabaseSync } from 'node:sqlite';
import { writeFile, access } from 'node:fs/promises';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { getCurrentTools } from '@earendil-works/pi-ai/utils/transcript';
import { obj } from '@earendil-works/pi-schema';
import { defineExtension, defineTool } from '@earendil-works/pi-durable';
import { createRuntime } from '../runtime.mjs';
import { createServer } from '../server.mjs';
import { App } from '../state.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { eventually, privateDir, launch, client, history } from './processes.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const query = '?actorId=alice&workspaceId=one';
const toolUse = (name, args) => message(call(name, args), { stopReason: 'toolUse' });
// A harmless tool for long tool-round scripts.
const inspector = defineExtension({ name: 'fixture.inspect', tools: [defineTool({ name: 'fx_inspect', description: 'Inspect',
  parameters: obj({}), replay: 'safe', execute: async () => ({ output: [{ type: 'text', text: 'inspected' }] }) })] });
const deps = (cwd, provider, extra = {}) => ({ ...provider, authorize: async requested => ({ ...requested,
  allowed: requested.actorId === 'alice' && requested.workspaceId === 'one', cwd }), invoke: async () => ({ status: 'done', result: {} }),
  extensions: [inspector], ...extra });
async function setup(t, responses, config = {}, options = {}) {
  const cwd = await privateDir('omakase-parity-');
  const provider = scriptedProvider(responses, options.provider);
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), ...config }, deps(cwd, provider, options.deps));
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const run = async (requestId, content = requestId) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };
  return { cwd, runtime, id, provider, run };
}
const exists = async path => {
  try { await access(path); return true; }
  catch (error) { if (error.code === 'ENOENT') return false; throw error; }
};

// ---- item 5: no silent truncation ---------------------------------------------------------------


const WINDOW = 4000;
const INPUTS = 60;
const filler = n => `${n} `.repeat(330).slice(0, 1000); // about 250 tokens per input
const compactionModel = { model: { contextWindow: WINDOW, maxTokens: 500 } };
const chars = messages => JSON.stringify(messages.filter(m => m.role !== 'system')).length;
const compactingModel = calls => context => {
  if (JSON.stringify(context.messages).includes('context summarization assistant')) { calls.summaries++; return message('SUMMARY: the person sent numbered filler.'); }
  if (chars(context.messages) > WINDOW * 4) { calls.overflows++; return message('', { stopReason: 'error', errorMessage: 'prompt is too long: context_length_exceeded' }); }
  calls.answers++;
  return message(`answer ${calls.answers}`);
};

// A thread that runs long, summarised on its own again and again: the agent
// answers every message, the context stays inside the window, and Rails' copy
// and the export still hold every message.
test('a long scripted conversation compacts natively instead of overflowing; history stays visible', async t => {
  const calls = { summaries: 0, overflows: 0, answers: 0 };
  const f = await setup(t, Array.from({ length: 3 * INPUTS }, () => compactingModel(calls)),
    { compaction: { reserveTokens: 1500, keepRecentTokens: 1000, backgroundTokens: 0 } }, { provider: compactionModel });
  for (let n = 1; n <= INPUTS; n++) assert.equal((await f.run(`input-${n}`, filler(n))).status, 'done', `input ${n}`);
  assert.ok(calls.summaries >= 3, `compacted ${calls.summaries} times`);
  assert.equal(calls.overflows, 0);
  assert.equal(calls.answers, INPUTS);
  const conversation = await f.runtime.harness.conversation(f.id, ctx);
  const stored = (await conversation.entries({ order: 'ascending' }, 1000, undefined, ctx)).items;
  assert.ok(stored.some(e => e.kind === 'pi.compaction'));
  assert.equal((await f.runtime.snapshot(f.id, scope)).status, 'done');
  const view = await history(after => f.runtime.entries(f.id, scope, after));
  assert.ok(view.some(e => e.role === 'summary' && /SUMMARY/.test(e.content)));
  // Every input stays in the Rails view; the model works from the compacted context.
  assert.equal(view.filter(e => e.role === 'user').length, INPUTS);
  assert.ok(chars((await conversation.context(ctx)).messages) < WINDOW * 4);
  const exported = await Array.fromAsync(await f.runtime.export(f.id, { ...scope, title: 'Long' }));
  assert.equal(exported.filter(line => line.message?.role === 'user').length, INPUTS);
  assert.equal(exported.filter(line => line.type === 'compaction').length, calls.summaries);
});

test('without compaction the same conversation overflows and fails', async t => {
  const calls = { summaries: 0, overflows: 0, answers: 0 };
  const f = await setup(t, Array.from({ length: 3 * INPUTS }, () => compactingModel(calls)), { compaction: { enabled: false } }, { provider: compactionModel });
  const statuses = [];
  for (let n = 1; n <= INPUTS; n++) statuses.push((await f.run(`input-${n}`, filler(n))).status);
  assert.ok(statuses.includes('unanswered'));
  assert.equal(calls.summaries, 0);
  assert.ok(calls.overflows >= 1);
  const view = await f.runtime.snapshot(f.id, scope);
  assert.equal(view.status, 'error');
  assert.deepEqual(view.failure, { reason: 'model_error' });
});

test('an invalid compaction setting refuses to start', async t => {
  const cwd = await privateDir('omakase-parity-compaction-');
  for (const compaction of [{ enabled: 'yes' }, { reserveTokens: -1 }, { unknown: 1 }]) {
    await assert.rejects(createRuntime({ storePath: join(cwd, `${Object.keys(compaction)[0]}.sqlite`), compaction },
      deps(cwd, scriptedProvider([]))), /invalid_compaction/);
  }
});

// ---- item 8: bounded retries and run failures ---------------------------------------------------

const transient = () => message('', { stopReason: 'error', errorMessage: '503 service temporarily unavailable (overloaded)' });

test('a retryable provider error is retried within the bound; each attempt reserves a request', async t => {
  const f = await setup(t, [transient(), transient(), message('recovered')], { limits: { retryBaseDelayMs: 5 } });
  assert.equal((await f.run('retry')).status, 'done');
  assert.equal(f.provider.faux.state.callCount, 3);
  assert.equal((await f.runtime.harness.snapshot(App, f.id, ctx)).bounds.requests, 3);
  const view = await f.runtime.snapshot(f.id, scope);
  assert.equal(view.status, 'done');
  assert.equal(view.failure, null);
});

test('retries stop at maxRetries and the run failure reaches the snapshot; permanent errors are not retried', async t => {
  const f = await setup(t, [transient(), transient(), transient(), message('never')], { limits: { maxRetries: 1, retryBaseDelayMs: 5 } });
  assert.equal((await f.run('exhaust')).status, 'unanswered');
  assert.equal(f.provider.faux.state.callCount, 2);
  const view = await f.runtime.snapshot(f.id, scope);
  assert.equal(view.status, 'error');
  assert.deepEqual(view.failure, { reason: 'model_error' });
  const permanent = await setup(t, [message('', { stopReason: 'error', errorMessage: 'manufactured invalid request' }), message('never')],
    { limits: { retryBaseDelayMs: 5 } });
  assert.equal((await permanent.run('permanent')).status, 'unanswered');
  assert.equal(permanent.provider.faux.state.callCount, 1);
  // The next run clears the failure.
  permanent.provider.faux.setResponses([message('fine')]);
  assert.equal((await permanent.run('next')).status, 'done');
  assert.equal((await permanent.runtime.snapshot(permanent.id, scope)).failure, null);
});

async function processSetup(extra = {}) {
  const cwd = await privateDir('omakase-parity-process-');
  return { cwd, storePath: join(cwd, 'state.sqlite'), sidecarToken: 'synthetic-sidecar-token-123', railsToken: 'synthetic-rails-token-456', ...extra };
}
async function crashDuringModelRequest(t, limits) {
  const config = await processSetup({ limits, responses: [{ fixtureHang: true }] });
  const owner = await launch(config, config.cwd, '-hang'); t.after(() => owner.stop('SIGKILL'));
  const api = client(owner, config);
  const { body: conversation } = await api('/v1/conversations', { requestId: 'create' });
  const path = `/v1/conversations/${conversation.id}`;
  await api(`${path}/submissions`, { requestId: 'hang', content: 'answer slowly' });
  await eventually(() => exists(join(config.cwd, 'model-started')));
  // Wait until the running generation attempt has actually been persisted to SQLite before crashing.
  await eventually(() => {
    const db = new DatabaseSync(config.storePath, { readOnly: true });
    try {
      return Boolean(db.prepare(
        "SELECT 1 FROM document_revisions r JOIN documents d ON d.id = r.document_id WHERE d.kind = 'pi.live' AND r.content LIKE '%\"generation\"%' LIMIT 1"
      ).get());
    } finally { db.close(); }
  }, 5000);
  await owner.stop('SIGKILL');
  const resumed = await launch({ ...config, responses: [message('answered after the crash')] }, config.cwd, '-resumed');
  t.after(() => resumed.stop());
  const resumedApi = client(resumed, config);
  const final = await eventually(async () => { const s = (await resumedApi(path + query)).body; return ['done', 'error', 'blocked'].includes(s.status) && s; }, 15000);
  return { ...final, entries: (await resumedApi(`${path}/entries${query}`)).body.entries };
}

test('a crash during a model request with no retry left ends the run `interrupted`, surfaced to Rails', async t => {
  const final = await crashDuringModelRequest(t, { maxRetries: 0 });
  assert.equal(final.status, 'error');
  assert.deepEqual(final.failure, { reason: 'interrupted' });
  assert.equal(final.entries.some(e => e.content === 'answered after the crash'), false);
});

test('a crash during a model request is retried once retries are allowed', async t => {
  const final = await crashDuringModelRequest(t, { maxRetries: 1, retryBaseDelayMs: 5 });
  assert.equal(final.status, 'done');
  assert.equal(final.failure, null);
  assert.ok(final.entries.some(e => e.content === 'answered after the crash'));
});

test('work the restart limit cuts off is reported `blocked` with reason restart_limit, not retried silently', async t => {
  const config = await processSetup({ limits: { restartLimit: 1 }, fixtureExtensions: ['sleep'], responses: [toolUse('fx_sleep', {})] });
  const owner = await launch(config, config.cwd, '-loop'); t.after(() => owner.stop());
  const api = client(owner, config);
  const { body: conversation } = await api('/v1/conversations', { requestId: 'create' });
  const path = `/v1/conversations/${conversation.id}`;
  await api(`${path}/submissions`, { requestId: 'sleep', content: 'sleep' });
  await eventually(() => exists(join(config.cwd, 'sleep-starts')));
  await owner.stop('SIGKILL');
  const resumed = await launch({ ...config, responses: [] }, config.cwd, '-loop-resumed'); t.after(() => resumed.stop());
  const resumedApi = client(resumed, config);
  const final = await eventually(async () => { const s = (await resumedApi(path + query)).body; return ['done', 'error', 'blocked'].includes(s.status) && s; }, 15000);
  assert.equal(final.status, 'blocked');
  assert.deepEqual(final.failure, { reason: 'restart_limit' });
  assert.equal((await resumedApi(`${path}/entries${query}`)).body.entries.find(e => e.toolName === 'fx_sleep')?.isError, true);
  const inspection = await resumed.inspect(conversation.id);
  assert.equal(inspection.liveTasks, 0);
  // No further model request after the crash loop: the run stops, as the 1.4 park did.
  assert.equal(inspection.modelCalls, 0);
});


// ---- mail into a busy, failed or stuck agent -----------------------------------------------------

test('a message that arrives while the agent works waits its turn and is answered next, not dropped', async t => {
  let release; const gate = new Promise(resolve => { release = resolve; });
  const seen = [];
  const f = await setup(t, [async () => { await gate; return message('first answer'); },
    context => { seen.push(JSON.stringify(context.messages)); return message('mail answer'); }]);
  const first = await f.runtime.submit(f.id, { ...scope, requestId: 'first', content: 'first' });
  await eventually(() => f.provider.faux.state.callCount === 1);
  const mail = await f.runtime.submit(f.id, { ...scope, requestId: 'mail', content: '[Concourse mail from a peer] hello', whenBusy: 'followUp' });
  release();
  assert.equal((await (await f.runtime.harness.submission(first.id, ctx)).wait(ctx)).status, 'done');
  assert.equal((await (await f.runtime.harness.submission(mail.id, ctx)).wait(ctx)).status, 'done');
  assert.match(seen.join(), /Concourse mail from a peer/);
  const { entries } = await f.runtime.entries(f.id, scope);
  assert.deepEqual(entries.filter(e => e.role === 'assistant').map(e => e.content), ['first answer', 'mail answer']);
});

test('mail that would wait its turn starts one at once when the agent is idle', async t => {
  const f = await setup(t, [message('answered at once')]);
  const mail = await f.runtime.submit(f.id, { ...scope, requestId: 'answer', content: '[Concourse mail from a peer] Booked.', whenBusy: 'followUp' });
  assert.notEqual(mail.status, 'queued');
  assert.equal((await (await f.runtime.harness.submission(mail.id, ctx)).wait(ctx)).status, 'done');
  assert.equal(f.provider.faux.state.callCount, 1);
  const { entries } = await f.runtime.entries(f.id, scope);
  assert.deepEqual(entries.filter(e => e.role === 'assistant').map(e => e.content), ['answered at once']);
});

test('a steer joins the turn the agent is in: the model reads it at its next step', async t => {
  let release; const gate = new Promise(resolve => { release = resolve; });
  const seen = [];
  const f = await setup(t, [async () => { await gate; return toolUse('fx_inspect', {}); },
    context => { seen.push(JSON.stringify(context.messages)); return message('changed course'); }]);
  const first = await f.runtime.submit(f.id, { ...scope, requestId: 'first', content: 'book Paris' });
  await eventually(() => f.provider.faux.state.callCount === 1);
  const steer = await f.runtime.submit(f.id, { ...scope, requestId: 'steer', content: '[Concourse mail from a peer] Rome, not Paris', whenBusy: 'steer' });
  release();
  assert.equal((await (await f.runtime.harness.submission(first.id, ctx)).wait(ctx)).status, 'done');
  await (await f.runtime.harness.submission(steer.id, ctx)).wait(ctx);
  assert.equal(f.provider.faux.state.callCount, 2, 'one turn, not a second');
  assert.match(seen[0], /Rome, not Paris/);
});

// Mail that steers (Rails' ConcourseAgent, CampfireBot) and arrives while a
// tool runs can't stop that call; it goes in as soon as the call returns,
// after its result, so the model reads it before doing anything more.
test('a cancel that arrives during a tool call is read at the next step, after that call, in the same turn', async t => {
  let release, started; const gate = new Promise(resolve => { release = resolve; });
  const running = new Promise(resolve => { started = resolve; });
  const slow = defineExtension({ name: 'fixture.slow', tools: [defineTool({ name: 'fx_book', description: 'Book',
    parameters: obj({}), replay: 'safe', execute: async () => { started(); await gate; return { output: [{ type: 'text', text: 'booked Paris' }] }; } })] });
  const seen = [];
  const f = await setup(t, [toolUse('fx_book', {}), context => { seen.push(context.messages); return message('cancelling Paris'); }],
    {}, { deps: { extensions: [inspector, slow] } });
  const first = await f.runtime.submit(f.id, { ...scope, requestId: 'first', content: 'book Paris' });
  await running;
  const cancel = await f.runtime.submit(f.id, { ...scope, requestId: 'cancel', content: '[Concourse mail from a peer] Cancel that.', whenBusy: 'steer' });
  release();
  assert.equal((await (await f.runtime.harness.submission(first.id, ctx)).wait(ctx)).status, 'done');
  await (await f.runtime.harness.submission(cancel.id, ctx)).wait(ctx);
  assert.equal(f.provider.faux.state.callCount, 2, 'one turn: the cancel did not wait for it to end');
  const said = seen[0].map(m => JSON.stringify(m.content));
  const result = said.findIndex(text => text.includes('booked Paris')), mail = said.findIndex(text => text.includes('Cancel that.'));
  assert.ok(result >= 0 && mail > result, 'the call\'s result, then the cancel');
});

test('a steer to an agent between turns wakes it, as any message does', async t => {
  const f = await setup(t, [message('first answer'), message('mail answer')]);
  assert.equal((await f.run('first')).status, 'done');
  const mail = await f.runtime.submit(f.id, { ...scope, requestId: 'mail', content: '[Concourse mail from a peer] Are you free Friday?', whenBusy: 'steer' });
  assert.equal((await (await f.runtime.harness.submission(mail.id, ctx)).wait(ctx)).status, 'done');
  const { entries } = await f.runtime.entries(f.id, scope);
  assert.deepEqual(entries.filter(e => e.role === 'assistant').map(e => e.content), ['first answer', 'mail answer']);
});

// A message waiting behind a stuck run is no move of the run's.
// Its frame says moved: false, so Rails' quiet clock keeps its start
// (Conversation#receive_frame); a frame where the run itself changed says true.
test('a frame that only changes the waiting list says the run did not move', async t => {
  let release; const gate = new Promise(resolve => { release = resolve; });
  const frames = [];
  const f = await setup(t, [async () => { await gate; return message('done'); }, message('still here')],
    { limits: { frameIntervalMs: 20 } }, { deps: { frame: async data => { frames.push(data); } } });
  const first = await f.runtime.submit(f.id, { ...scope, requestId: 'first', content: 'book Paris' });
  await eventually(() => frames.some(frame => frame.busy));
  assert.equal(frames.find(frame => frame.busy).moved, true, 'the run starting moved it');
  await f.runtime.submit(f.id, { ...scope, requestId: 'later', content: 'Are you there?', whenBusy: 'followUp' });
  await eventually(() => frames.some(frame => frame.queued?.length === 1));
  assert.equal(frames.find(frame => frame.queued?.length === 1).moved, false, 'a message waiting is no move of the run');
  release();
  assert.equal((await (await f.runtime.harness.submission(first.id, ctx)).wait(ctx)).status, 'done');
  await eventually(() => frames.some(frame => frame.busy === false));
  assert.equal(frames.find(frame => frame.busy === false).moved, true, 'the run ending moved it');
});

test('a waiting message shows as queued, and can become a steer before the agent takes it in', async t => {
  let release; const gate = new Promise(resolve => { release = resolve; });
  const seen = [], frames = [];
  const f = await setup(t, [async () => { await gate; return toolUse('fx_inspect', {}); },
    context => { seen.push(JSON.stringify(context.messages)); return message('changed course'); }],
    { limits: { frameIntervalMs: 20 } }, { deps: { frame: async data => { frames.push(data); } } });
  const first = await f.runtime.submit(f.id, { ...scope, requestId: 'first', content: 'book Paris' });
  await eventually(() => f.provider.faux.state.callCount === 1);
  const later = await f.runtime.submit(f.id, { ...scope, requestId: 'later', content: 'Rome, not Paris', whenBusy: 'followUp' });
  assert.deepEqual((await f.runtime.snapshot(f.id, scope)).queued, [{ id: String(later.id), mode: 'followUp', text: 'Rome, not Paris', pictures: 0 }]);
  await eventually(() => frames.some(frame => frame.queued?.length === 1));

  assert.deepEqual(await f.runtime.changeQueued(f.id, { ...scope, id: String(later.id), whenBusy: 'steer' }), { changed: true });
  assert.deepEqual((await f.runtime.snapshot(f.id, scope)).queued.map(item => [item.id, item.mode, item.text]), [[String(later.id), 'steer', 'Rome, not Paris']]);
  release();
  assert.equal((await (await f.runtime.harness.submission(first.id, ctx)).wait(ctx)).status, 'done');
  assert.equal(f.provider.faux.state.callCount, 2, 'taken in as a steer: one turn, not a second');
  assert.match(seen[0], /Rome, not Paris/);
  assert.deepEqual((await f.runtime.snapshot(f.id, scope)).queued, []);
  // Taken in: nothing left to change.
  assert.deepEqual(await f.runtime.changeQueued(f.id, { ...scope, id: String(later.id), whenBusy: 'followUp' }), { changed: false });
  await eventually(() => frames.at(-1)?.busy === false);
  assert.deepEqual(frames.at(-1).queued ?? frames.findLast(frame => frame.queued).queued, []);
});

// Mail from anyone gets the person's controls. Each is one commit on the
// inbox and keeps the message's id, so across a restart every message is
// still taken in once, in the order the queue was left in, its words (and a
// Concourse task with them) unchanged.
test('waiting messages switched, sent now and moved are each taken in once, in their new order, after a restart', async t => {
  // The first turn stays on its model call until the sidecar closes.
  const f = await setup(t, [async (_, options) => {
    await new Promise(resolve => options.signal.addEventListener('abort', resolve));
    return message('never');
  }]);
  await f.runtime.submit(f.id, { ...scope, requestId: 'first', content: 'book Paris' });
  await eventually(() => f.provider.faux.state.callCount === 1);
  const queue = async (requestId, content, whenBusy) => String((await f.runtime.submit(f.id, { ...scope, requestId, content, whenBusy })).id);
  const dinner = await queue('dinner', 'And book dinner', 'followUp');
  const taxi = await queue('taxi', '[Campfire from Maya in Trips.] And a taxi', 'followUp');
  const mail = await queue('mail', '[Concourse mail from acme/sam, task 9.] Rome, not Paris', 'steer');
  const order = async () => (await f.runtime.snapshot(f.id, scope)).queued.map(item => [item.id, item.mode]);

  assert.deepEqual(await f.runtime.changeQueued(f.id, { ...scope, id: mail, whenBusy: 'followUp' }), { changed: true });
  assert.deepEqual(await f.runtime.moveQueued(f.id, { ...scope, id: mail, to: 'up' }), { moved: true });
  assert.deepEqual(await order(), [[dinner, 'followUp'], [mail, 'followUp'], [taxi, 'followUp']]);
  assert.deepEqual(await f.runtime.changeQueued(f.id, { ...scope, id: taxi, whenBusy: 'steer', first: true }), { changed: true });
  assert.deepEqual(await f.runtime.moveQueued(f.id, { ...scope, id: dinner, to: 'down' }), { moved: true });
  assert.deepEqual(await order(), [[taxi, 'steer'], [mail, 'followUp'], [dinner, 'followUp']]);
  await assert.rejects(f.runtime.moveQueued(f.id, { ...scope, id: mail, to: 'sideways' }), { status: 422 });
  await assert.rejects(f.runtime.moveQueued(f.id, { actorId: 'mallory', workspaceId: 'one', id: mail, to: 'up' }), { status: 404 });

  await f.runtime.close();
  const provider = scriptedProvider(Array.from({ length: 6 }, (_, n) => () => message(`answer ${n}`)));
  const reopened = await createRuntime({ storePath: join(f.cwd, 'state.sqlite') }, deps(f.cwd, provider));
  t.after(() => reopened.close());
  await eventually(async () => (await reopened.snapshot(f.id, scope)).status === 'done');
  const said = (await reopened.entries(f.id, scope)).entries.filter(e => e.role === 'user').map(e => e.content);
  assert.deepEqual(said.map(text => text.replace(/\n\n<current_date>[\s\S]*$/, '')), ['book Paris', '[Campfire from Maya in Trips.] And a taxi',
    '[Concourse mail from acme/sam, task 9.] Rome, not Paris', 'And book dinner']);
  assert.deepEqual(await reopened.moveQueued(f.id, { ...scope, id: mail, to: 'up' }), { moved: false });
});

// The 15 November case: mail and Campfire queued as steers while the agent
// waited, then the person steered. His steer goes ahead of theirs, and his
// second after his first; the same request again moves nothing.
test('the person\'s own steer goes ahead of steers from others, after his own earlier ones', async t => {
  let release; const gate = new Promise(resolve => { release = resolve; });
  // A failed assertion closes the sidecar; the abort ends the held call.
  const f = await setup(t, [async (_, options) => {
    await Promise.race([gate, new Promise(resolve => options.signal.addEventListener('abort', resolve))]);
    return message('first answer');
  }, ...Array.from({ length: 6 }, (_, n) => () => message(`answer ${n}`))]);
  const first = await f.runtime.submit(f.id, { ...scope, requestId: 'first', content: 'book Paris' });
  await eventually(() => f.provider.faux.state.callCount === 1);
  const queue = async (requestId, content, extra = {}) =>
    String((await f.runtime.submit(f.id, { ...scope, requestId, content, whenBusy: 'steer', ...extra })).id);
  const sam = await queue('sam', '[Concourse mail from acme/sam, task 9.] Rome?');
  const maya = await queue('maya', '[Campfire from Maya in Trips.] Taxi?');
  const lee = await queue('lee', '[Concourse mail from acme/lee, task 10.] Hotel?');
  const stop = await queue('stop', 'Stop, I changed my mind', { fromPerson: true });
  const order = async () => (await f.runtime.snapshot(f.id, scope)).queued.map(item => item.id);
  assert.deepEqual(await order(), [stop, sam, maya, lee]);
  const lisbon = await queue('lisbon', 'Lisbon instead', { fromPerson: true });
  assert.deepEqual(await order(), [stop, lisbon, sam, maya, lee]);
  assert.equal(await queue('stop', 'Stop, I changed my mind', { fromPerson: true }), stop);
  assert.deepEqual(await order(), [stop, lisbon, sam, maya, lee], 'a repeated request moves nothing');

  release();
  assert.equal((await (await f.runtime.harness.submission(first.id, ctx)).wait(ctx)).status, 'done');
  await eventually(async () => (await f.runtime.snapshot(f.id, scope)).status === 'done');
  const said = (await f.runtime.entries(f.id, scope)).entries.filter(e => e.role === 'user').map(e => e.content.replace(/\n\n<current_date>[\s\S]*$/, ''));
  assert.deepEqual(said, ['book Paris', 'Stop, I changed my mind', 'Lisbon instead', '[Concourse mail from acme/sam, task 9.] Rome?',
    '[Campfire from Maya in Trips.] Taxi?', '[Concourse mail from acme/lee, task 10.] Hotel?']);
});

test('a waiting message taken back is never answered, and the run it waited behind still ends done', async t => {
  let release; const gate = new Promise(resolve => { release = resolve; });
  const seen = [];
  const f = await setup(t, [async () => { await gate; return message('first answer'); },
    context => { seen.push(JSON.stringify(context.messages)); return message('never'); }]);
  const first = await f.runtime.submit(f.id, { ...scope, requestId: 'first', content: 'first' });
  await eventually(() => f.provider.faux.state.callCount === 1);
  const later = await f.runtime.submit(f.id, { ...scope, requestId: 'later', content: 'oops' });
  assert.deepEqual(await f.runtime.withdrawQueued(f.id, { ...scope, id: String(later.id) }), { withdrawn: true });
  assert.deepEqual(await f.runtime.withdrawQueued(f.id, { ...scope, id: String(later.id) }), { withdrawn: false });
  release();
  assert.equal((await (await f.runtime.harness.submission(first.id, ctx)).wait(ctx)).status, 'done');
  await eventually(async () => (await f.runtime.snapshot(f.id, scope)).status === 'done');
  assert.equal(f.provider.faux.state.callCount, 1);
  assert.deepEqual(seen, []);
  // Another conversation's message is not this one's to take back.
  await assert.rejects(f.runtime.withdrawQueued(f.id, { actorId: 'mallory', workspaceId: 'one', id: String(later.id) }), { status: 404 });
});

test('an agent whose last run failed answers the next message', async t => {
  const f = await setup(t, [message('', { stopReason: 'error', errorMessage: 'manufactured invalid request' }), message('back')]);
  assert.equal((await f.run('fails')).status, 'unanswered');
  assert.equal((await f.runtime.snapshot(f.id, scope)).status, 'error');
  assert.equal((await f.run('[Concourse mail from a peer] hello')).status, 'done');
  assert.equal((await f.runtime.snapshot(f.id, scope)).status, 'done');
});

test('an agent stuck after a crash loop answers the next message', async t => {
  const config = await processSetup({ limits: { restartLimit: 1 }, fixtureExtensions: ['sleep'], responses: [toolUse('fx_sleep', {})] });
  const owner = await launch(config, config.cwd, '-stuck'); t.after(() => owner.stop());
  const { body: conversation } = await client(owner, config)('/v1/conversations', { requestId: 'create' });
  const path = `/v1/conversations/${conversation.id}`;
  await client(owner, config)(`${path}/submissions`, { requestId: 'sleep', content: 'sleep' });
  await eventually(() => exists(join(config.cwd, 'sleep-starts')));
  await owner.stop('SIGKILL');
  const stuck = await launch({ ...config, responses: [message('back')] }, config.cwd, '-stuck-1'); t.after(() => stuck.stop());
  const api = client(stuck, config);
  await eventually(async () => (await api(path + query)).body.status === 'blocked', 15000);
  assert.equal((await api(`${path}/submissions`, { requestId: 'mail', content: '[Concourse mail from a peer] hello' })).status, 202);
  const final = await eventually(async () => { const s = (await api(path + query)).body; return ['done', 'error', 'blocked'].includes(s.status) &&
    (await api(`${path}/entries${query}`)).body.entries.some(e => e.content === 'back') && s; }, 15000);
  assert.equal(final.status, 'done');
});
