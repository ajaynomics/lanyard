// A summary the model's provider refuses (a safety filter, not an error that
// passes): retried once on another offered model, and, refused there too, not
// asked for again on its own after every turn. Scripted models only.
import assert from 'node:assert/strict';
import http from 'node:http';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { LiveDoc, UsageDoc } from '@earendil-works/pi-durable';
import { GATEWAY_PROVIDER } from '../ai-gateway.mjs';
import { Admission, App } from '../state.mjs';
import * as sidecar from '../runtime.mjs';

// Through the module, so a missing export fails its own test.
const { createRuntime, failureReason, DEFAULT_LIMITS } = sidecar;
const summaryFallback = (...args) => sidecar.summaryFallback(...args);
const refusedSummary = message => sidecar.refusedSummary(message);
import { scriptedProvider, fauxAssistantMessage as message } from './scripted-provider.mjs';
import { eventually, privateDir } from './processes.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const summarising = context => JSON.stringify(context.messages).includes('context summarization assistant');
// What Anthropic's `stop_reason: "refusal"` becomes in pi-ai: an error, with the provider's stop reason kept raw.
const refusal = () => ({ ...message('', { stopReason: 'error', errorMessage: 'Safeguards flagged this message.' }), rawStopReason: 'refusal' });
const WINDOW = 4000;
const filler = n => `${n} `.repeat(330).slice(0, 1000);
// The conversation's own model, and a lighter one the install also offers.
const MODELS = [{ id: 'scripted', reasoning: true, contextWindow: WINDOW, maxTokens: 500, cost: { input: 4, output: 20, cacheRead: 0, cacheWrite: 0 } },
  { id: 'lighter', reasoning: true, contextWindow: WINDOW, maxTokens: 500, cost: { input: 1, output: 5, cacheRead: 0, cacheWrite: 0 } }];
const ROUTES = MODELS.map(model => ({ provider: 'fixture', modelId: model.id }));

// Every answer and summary from one script; `refuses` says which models refuse to summarise.
function script(calls, refuses) {
  return Array.from({ length: 400 }, () => (context, _options, _state, model) => {
    if (!summarising(context)) return message('answer');
    calls.push(model.id);
    return refuses.includes(model.id) ? refusal() : message('SUMMARY: the person sent numbered filler.');
  });
}

async function setup(t, responses, { config = {}, deps = {} } = {}) {
  const cwd = await privateDir('omakase-refusal-');
  const provider = scriptedProvider(responses, { models: MODELS });
  const frames = [];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { maxRetries: 0, frameIntervalMs: 5 }, ...config }, {
    ...provider, routes: ROUTES, authorize: async requested => ({ ...requested, allowed: true, cwd }),
    invoke: async () => ({ status: 'done', result: {} }), frame: async payload => { frames.push(payload); }, ...deps });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const run = async (requestId, content = requestId) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };
  return { runtime, id, run, frames };
}

test('a refusal is told by the provider\'s stop reason, not its words', () => {
  assert.equal(refusedSummary(refusal()), true);
  for (const raw of ['refusal', 'sensitive', 'content_filter', 'SAFETY', 'PROHIBITED_CONTENT', 'guardrail_intervened', 'incomplete.content_filter'])
    assert.equal(refusedSummary({ stopReason: 'error', rawStopReason: raw }), true, raw);
  assert.equal(refusedSummary(message('', { stopReason: 'error', errorMessage: 'refused: 429 rate limited' })), false);
  assert.equal(refusedSummary({ ...message('SUMMARY'), rawStopReason: 'end_turn' }), false);
});

test('the fallback is the cheapest other offered model of the same provider whose window holds as much; config may name one or none', () => {
  const catalogue = {
    'p/big': { contextWindow: 1000000, cost: { input: 4 } }, 'p/mid': { contextWindow: 1000000, cost: { input: 2 } },
    'p/tiny': { contextWindow: 200000, cost: { input: 0.5 } }, 'p/small': { contextWindow: 1000000, cost: { input: 0.1 } },
    'q/cheap': { contextWindow: 1000000, cost: { input: 0.01 } } };
  const routes = Object.keys(catalogue).map(name => ({ provider: name.split('/')[0], modelId: name.split('/')[1] }));
  const modelOf = route => catalogue[`${route.provider}/${route.modelId}`];
  const name = route => route && `${route.provider}/${route.modelId}`;
  assert.equal(name(summaryFallback(routes[0], routes, modelOf)), 'p/small');
  assert.equal(name(summaryFallback(routes[3], routes, modelOf)), 'p/mid');
  // Another provider only when the conversation's has nothing that fits.
  assert.equal(name(summaryFallback({ provider: 'q', modelId: 'cheap' }, routes, modelOf)), 'p/small');
  assert.equal(name(summaryFallback(routes[0], routes, modelOf, 'p/mid')), 'p/mid');
  assert.equal(summaryFallback(routes[0], routes, modelOf, false), undefined);
  assert.equal(summaryFallback(routes[1], [routes[1]], modelOf), undefined);
  assert.equal(DEFAULT_LIMITS.summaryBackoffMs, 1800000);
});

test('refused on the conversation\'s model, the summary is written by the fallback, which is recorded on the summary and in usage', async t => {
  const calls = [];
  const f = await setup(t, script(calls, ['scripted']), { config: { compaction: { keepRecentTokens: 1, reserveTokens: 1500, backgroundTokens: 0 } } });
  for (const words of ['first', 'second']) assert.equal((await f.run(words)).status, 'done');
  await f.runtime.compact(f.id, { ...scope, requestId: 'c-1' });
  const entries = async () => (await f.runtime.entries(f.id, scope)).entries;
  const summary = await eventually(async () => (await entries()).find(entry => entry.role === 'summary'));
  assert.deepEqual(calls, ['scripted', 'lighter']);
  assert.match(summary.content, /SUMMARY: the person sent numbered filler\./);
  assert.match(summary.content, /Summarized by fixture\/lighter: fixture\/scripted's provider refused/);
  const usage = await f.runtime.harness.snapshot(UsageDoc, f.id, ctx);
  assert.ok(usage.models['fixture/lighter']?.input > 0, 'the fallback\'s summary is counted');
  assert.ok(usage.models['fixture/scripted']?.input > 0, 'the refused request is counted too');
  const view = await f.runtime.snapshot(f.id, scope);
  assert.equal(view.compactionFailed, null);
});

test('refused on every model: one failure that says why, no summary on its own until the back-off ends, /compact any time', async t => {
  const calls = [];
  let now = Date.parse('2026-01-01T00:00:00Z');
  const f = await setup(t, script(calls, ['scripted', 'lighter']), {
    config: { compaction: { reserveTokens: 1500, keepRecentTokens: 1000, backgroundTokens: 0 }, limits: { maxRetries: 0, frameIntervalMs: 5, summaryBackoffMs: 600000 } },
    deps: { now: () => now } });
  const statuses = [];
  let n = 0;
  while (calls.length === 0 && n < 40) statuses.push((await f.run(`input-${++n}`, filler(n))).status);
  assert.ok(calls.length > 0, 'compaction did not trigger within 40 turns');
  assert.deepEqual(calls, ['scripted', 'lighter'], 'one refused summary, retried once on the fallback');
  assert.equal(statuses.at(-1), 'unanswered');
  const view = await f.runtime.snapshot(f.id, scope);
  assert.deepEqual(view.failure, { reason: 'compaction_refused' });
  assert.deepEqual(view.compactionFailed, { trigger: 'threshold', reason: 'refused' });
  await eventually(() => f.frames.some(frame => frame.compactionFailed?.reason === 'refused'));
  assert.doesNotMatch(JSON.stringify([view, f.frames]), /Safeguards flagged/);
  assert.match((await f.runtime.harness.snapshot(LiveDoc, f.id, ctx)).compactionFailure.error, /Safeguards flagged/);

  // Over the threshold every turn, yet nothing is summarised and every turn is answered.
  for (let more = 0; more < 4; more++) assert.equal((await f.run(`later-${more}`, filler(n + more))).status, 'done');
  assert.equal(calls.length, 2);

  // The person can still ask for one.
  await f.runtime.compact(f.id, { ...scope, requestId: 'c-1' });
  await eventually(() => calls.length === 4);
  await eventually(async () => (await f.runtime.snapshot(f.id, scope)).compaction === null);

  // Once the back-off has passed, the threshold asks again.
  now += 600001;
  await f.run('after-backoff', filler(99));
  assert.ok(calls.length > 4, `asked again after the back-off: ${calls.length}`);
});

test('the reason a run that waited for a refused summary stopped', () => {
  assert.equal(failureReason({ reason: 'model_error', detail: 'Compaction failed: Summarization failed: summary_refused: words' }), 'compaction_refused');
  assert.equal(failureReason({ reason: 'model_error', detail: 'Compaction failed: Summarization failed: other words' }), 'compaction_failed');
});

// A non-error stopReason with a provider safety rawStopReason (e.g. Bedrock guardrail / content_filter on the gateway):
// summaryModels must force stopReason: 'error' so pi-durable keeps SUMMARY_REFUSED instead of swallowing it.
test('a refused summary with a non-error stopReason on a gateway route ends loudly as compaction_refused', async t => {
  const cwd = await privateDir('omakase-refusal-gw-');
  const gwModel = { id: 'bedrock/claude-sonnet-5-5', reasoning: true, contextWindow: WINDOW, maxTokens: 500,
    cost: { input: 3, output: 15, cacheRead: 0, cacheWrite: 0 } };
  const gwCalls = [];
  const responses = Array.from({ length: 400 }, () => context => {
    if (!summarising(context)) return message('answer');
    gwCalls.push('summary');
    return { ...message('', { stopReason: 'length' }), rawStopReason: 'guardrail_intervened' };
  });
  const provider = scriptedProvider(responses, { provider: GATEWAY_PROVIDER, models: [gwModel] });
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'),
    compaction: { reserveTokens: 1500, keepRecentTokens: 1000, backgroundTokens: 0 },
    limits: { maxRetries: 0, frameIntervalMs: 5, summaryBackoffMs: 600000 } }, {
    ...provider, routes: [{ provider: GATEWAY_PROVIDER, modelId: gwModel.id }],
    authorize: async requested => ({ ...requested, allowed: true, cwd }),
    invoke: async () => ({ status: 'done', result: {} }), frame: async () => {} });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const run = async (requestId, content) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };
  let last;
  for (let n = 1; gwCalls.length === 0 && n < 40; n++) last = await run(`gw-${n}`, filler(n));
  assert.deepEqual(gwCalls, ['summary']);
  assert.equal(last.status, 'unanswered');
  const view = await runtime.snapshot(id, scope);
  assert.deepEqual(view.failure, { reason: 'compaction_refused' });
  assert.deepEqual(view.compactionFailed, { trigger: 'threshold', reason: 'refused' });
  assert.equal(view.compaction, null);
});

// A real gateway summary stream held open on a localhost HTTP server honours the idle AbortSignal,
// closes the socket, and ends the turn loudly within its idle budget (no sleeps).
test('a hung gateway summary stream honours the idle signal and ends the turn loudly within its budget', async t => {
  const cwd = await privateDir('omakase-summary-hang-');
  const sockets = new Set();
  let summaryStarted, summaryClosed;
  const hungEntered = new Promise(resolve => { summaryStarted = resolve; });
  const closedPromise = new Promise(resolve => { summaryClosed = resolve; });
  const sse = events => events.map(([event, data]) => `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`).join('');
  // Report input_tokens above compactAtTokens (2500) so the next turn triggers blocking threshold compaction.
  const usage = { input_tokens: 2600, output_tokens: 100 };
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', chunk => chunks.push(chunk));
    req.on('end', () => {
      const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      // The summary prompt itself: an Anthropic summary is now asked in the conversation's own request, with its
      // system prompt, not Durable's summarizer's (agent/patches.mjs, #1528).
      const isSummary = JSON.stringify(body).includes('Create a structured context checkpoint summary');
      if (isSummary) {
        res.writeHead(200, { 'content-type': 'text/event-stream' });
        res.write(': keep-alive\n\n');
        req.on('close', () => summaryClosed());
        summaryStarted();
        return;
      }
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      res.end(sse([
        ['message_start', { type: 'message_start', message: { id: 'msg_1', type: 'message', role: 'assistant', model: body.model, content: [], stop_reason: null, usage } }],
        ['content_block_start', { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }],
        ['content_block_delta', { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'answer' } }],
        ['content_block_stop', { type: 'content_block_stop', index: 0 }],
        ['message_delta', { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage }],
        ['message_stop', { type: 'message_stop' }],
      ]));
    });
  });
  server.on('connection', s => { sockets.add(s); s.on('close', () => sockets.delete(s)); });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(async () => { for (const s of sockets) s.destroy(); await new Promise(resolve => server.close(resolve)); });
  const { port } = server.address();

  const scheduled = [];
  let nextId = 1;
  const timers = {
    setTimeout(fn, ms) { const entry = { id: nextId++, fn, ms, cleared: false }; scheduled.push(entry); return entry; },
    clearTimeout(entry) { if (entry) entry.cleared = true; }
  };
  const IDLE_MS = 300000;
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'),
    gatewayUrl: `http://127.0.0.1:${port}`, gatewayKey: 'synthetic-gateway-key',
    compactAtTokens: 2500, compaction: { reserveTokens: 1500, keepRecentTokens: 1000, backgroundTokens: 0 },
    limits: { maxRetries: 0, frameIntervalMs: 5, requestIdleMs: IDLE_MS } }, {
    authorize: async requested => ({ ...requested, allowed: true, cwd }),
    invoke: async () => ({ status: 'done', result: {} }), frame: async () => {}, timers });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const run = async (requestId, content) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };

  let hung = false;
  hungEntered.then(() => { hung = true; });
  let turnPromise;
  for (let n = 1; n < 40; n++) {
    turnPromise = run(`hang-${n}`, filler(n));
    const outcome = await Promise.race([turnPromise, hungEntered.then(() => 'hung')]);
    if (outcome === 'hung' || hung) break;
    assert.equal(outcome.status, 'done');
  }
  assert.equal(hung, true, 'blocking threshold compaction started on the gateway');

  const active = scheduled.filter(entry => !entry.cleared && entry.ms === IDLE_MS);
  assert.ok(active.length >= 1, `expected an active ${IDLE_MS}ms idle timer for the hung summary call`);
  for (const entry of active) entry.fn();

  let guard;
  const outcome = await Promise.race([turnPromise, new Promise((_, reject) => {
    guard = setTimeout(() => reject(new Error('compaction_stalled_after_idle_timeout')), 1000);
    guard.unref();
  })]).finally(() => clearTimeout(guard));
  await closedPromise;

  assert.equal(outcome.status, 'unanswered');
  const view = await runtime.snapshot(id, scope);
  assert.deepEqual(view.failure, { reason: 'compaction_failed' });
  assert.deepEqual(view.compactionFailed, { trigger: 'threshold' });
  assert.equal(view.compaction, null);
  assert.match((await runtime.harness.snapshot(LiveDoc, id, ctx)).compactionFailure.error, /request_timeout/);
});

test('a timed-out summary reserve aborts authorize via its signal and counts no request', async t => {
  const cwd = await privateDir('omakase-summary-reserve-hang-');
  const gwModel = { id: 'bedrock/claude-sonnet-5-5', reasoning: true, contextWindow: WINDOW, maxTokens: 500,
    cost: { input: 3, output: 15, cacheRead: 0, cacheWrite: 0 } };
  const provider = scriptedProvider(Array.from({ length: 400 }, () => message('answer')), { provider: GATEWAY_PROVIDER, models: [gwModel] });

  const scheduled = [];
  let nextId = 1;
  const timers = {
    setTimeout(fn, ms) { const entry = { id: nextId++, fn, ms, cleared: false }; scheduled.push(entry); return entry; },
    clearTimeout(entry) { if (entry) entry.cleared = true; }
  };
  let reserveStarted;
  const reserveHung = new Promise(resolve => { reserveStarted = resolve; });
  const IDLE_MS = 300000;
  let id, runtime, receivedSignal, requestsBefore;
  runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'),
    compaction: { reserveTokens: 1500, keepRecentTokens: 1000, backgroundTokens: 0 },
    limits: { maxRetries: 0, frameIntervalMs: 5, requestIdleMs: IDLE_MS } }, {
    ...provider, routes: [{ provider: GATEWAY_PROVIDER, modelId: gwModel.id }],
    authorize: async (requested, signal) => {
      if (id && 'gateway' in requested && (await runtime.harness.snapshot(LiveDoc, id, ctx))?.compactions?.length) {
        receivedSignal = signal;
        requestsBefore = (await runtime.harness.snapshot(App, id, ctx)).bounds.requests;
        reserveStarted();
        return new Promise((_resolve, reject) => {
          signal?.addEventListener('abort', () => reject(signal.reason ?? new Error('aborted')), { once: true });
        });
      }
      return { ...requested, allowed: true, cwd };
    },
    invoke: async () => ({ status: 'done', result: {} }), frame: async () => {}, timers });
  t.after(() => runtime.close());
  ({ id } = await runtime.create({ ...scope, requestId: 'create' }));
  const run = async (requestId, content) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };

  let hung = false;
  reserveHung.then(() => { hung = true; });
  let turnPromise;
  for (let n = 1; n < 40; n++) {
    turnPromise = run(`fill-${n}`, filler(n));
    const outcome = await Promise.race([turnPromise, reserveHung.then(() => 'hung')]);
    if (outcome === 'hung' || hung) break;
    assert.equal(outcome.status, 'done');
  }
  assert.equal(hung, true, 'compaction summary access check hung');
  assert.ok(receivedSignal instanceof AbortSignal, 'authorize must receive the turn/idle AbortSignal');
  assert.equal(receivedSignal.aborted, false);

  const active = scheduled.filter(entry => !entry.cleared && entry.ms === IDLE_MS);
  assert.ok(active.length >= 1, `expected an active ${IDLE_MS}ms idle timer while authorize hangs`);
  for (const entry of active) entry.fn();

  let guard;
  const outcome = await Promise.race([turnPromise, new Promise((_, reject) => {
    guard = setTimeout(() => reject(new Error('reserve_stalled_after_idle_timeout')), 500);
    guard.unref();
  })]).finally(() => clearTimeout(guard));

  assert.equal(receivedSignal.aborted, true, 'the fake authorize must see its signal aborted');
  assert.equal((await runtime.harness.snapshot(App, id, ctx)).bounds.requests, requestsBefore, 'a timed-out reserve must not count a request');
  assert.equal(outcome.status, 'unanswered');
  const view = await runtime.snapshot(id, scope);
  assert.deepEqual(view.failure, { reason: 'compaction_failed' });
  assert.equal(view.compaction, null);
  assert.match((await runtime.harness.snapshot(LiveDoc, id, ctx)).compactionFailure.error, /request_timeout/);
});

// An abort that lands after authorize returns (past :1321) while crashLoopedRound
// awaits harness.conversation must still be caught inside harness.commit (:1329),
// counting no request and never calling the summary model.
test('a summary abort landing between authorize and commit counts no request and ends loudly', async t => {
  const cwd = await privateDir('omakase-summary-commit-abort-');
  const gwModel = { id: 'bedrock/claude-sonnet-5-5', reasoning: true, contextWindow: WINDOW, maxTokens: 500,
    cost: { input: 3, output: 15, cacheRead: 0, cacheWrite: 0 } };
  let summaryModelCalls = 0;
  const provider = scriptedProvider(Array.from({ length: 400 }, () => context => {
    if (summarising(context)) { summaryModelCalls++; return message('SUMMARY: should not run'); }
    return message('answer');
  }), { provider: GATEWAY_PROVIDER, models: [gwModel] });

  const scheduled = [];
  let nextId = 1;
  const timers = {
    setTimeout(fn, ms) { const entry = { id: nextId++, fn, ms, cleared: false }; scheduled.push(entry); return entry; },
    clearTimeout(entry) { if (entry) entry.cleared = true; }
  };
  const IDLE_MS = 300000;
  let id, runtime, requestsBefore, abortDuringCrashLoop = false, abortedAfterAuthorize = false;
  runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'),
    compaction: { reserveTokens: 1500, keepRecentTokens: 1000, backgroundTokens: 0 },
    limits: { maxRetries: 0, frameIntervalMs: 5, requestIdleMs: IDLE_MS } }, {
    ...provider, routes: [{ provider: GATEWAY_PROVIDER, modelId: gwModel.id }],
    authorize: async (requested, signal) => {
      if (id && 'gateway' in requested && (await runtime.harness.snapshot(LiveDoc, id, ctx))?.compactions?.length) {
        assert.equal(signal?.aborted, false, 'signal is still live when authorize returns');
        requestsBefore = (await runtime.harness.snapshot(App, id, ctx)).bounds.requests;
        abortDuringCrashLoop = true;
      }
      return { ...requested, allowed: true, cwd };
    },
    invoke: async () => ({ status: 'done', result: {} }), frame: async () => {}, timers });
  t.after(() => runtime.close());
  ({ id } = await runtime.create({ ...scope, requestId: 'create' }));

  const origConversation = runtime.harness.conversation.bind(runtime.harness);
  runtime.harness.conversation = async (...args) => {
    const conv = await origConversation(...args);
    if (abortDuringCrashLoop) {
      abortDuringCrashLoop = false;
      abortedAfterAuthorize = true;
      const active = scheduled.filter(entry => !entry.cleared && entry.ms === IDLE_MS);
      assert.ok(active.length >= 1, `expected an active ${IDLE_MS}ms idle timer during crashLoopedRound`);
      for (const entry of active) entry.fn();
    }
    return conv;
  };

  const run = async (requestId, content) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };

  let last;
  for (let n = 1; !abortedAfterAuthorize && n < 40; n++) {
    last = await run(`commit-abort-${n}`, filler(n));
    if (!abortedAfterAuthorize) assert.equal(last.status, 'done');
  }
  assert.equal(abortedAfterAuthorize, true, 'abort fired during crashLoopedRound after authorize returned');
  assert.equal(summaryModelCalls, 0, 'aborted summary must not reach the model provider');
  assert.equal((await runtime.harness.snapshot(App, id, ctx)).bounds.requests, requestsBefore, 'abort before commit must not count a request');
  assert.equal(last.status, 'unanswered');
  const view = await runtime.snapshot(id, scope);
  assert.deepEqual(view.failure, { reason: 'compaction_failed' });
  assert.equal(view.compaction, null);
  assert.match((await runtime.harness.snapshot(LiveDoc, id, ctx)).compactionFailure.error, /request_timeout/);
});

test('a summary abort landing after authorize returns skips crashLoopedRound and commit', async t => {
  const cwd = await privateDir('omakase-summary-post-auth-abort-');
  const gwModel = { id: 'bedrock/claude-sonnet-5-5', reasoning: true, contextWindow: WINDOW, maxTokens: 500,
    cost: { input: 3, output: 15, cacheRead: 0, cacheWrite: 0 } };
  let summaryModelCalls = 0;
  const provider = scriptedProvider(Array.from({ length: 400 }, () => context => {
    if (summarising(context)) { summaryModelCalls++; return message('SUMMARY: should not run'); }
    return message('answer');
  }), { provider: GATEWAY_PROVIDER, models: [gwModel] });

  const scheduled = [];
  let nextId = 1;
  const timers = {
    setTimeout(fn, ms) { const entry = { id: nextId++, fn, ms, cleared: false }; scheduled.push(entry); return entry; },
    clearTimeout(entry) { if (entry) entry.cleared = true; }
  };
  const IDLE_MS = 300000;
  let id, runtime, requestsBefore, abortedInAuthorize = false, conversationCallsAfterAbort = 0;
  runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'),
    compaction: { reserveTokens: 1500, keepRecentTokens: 1000, backgroundTokens: 0 },
    limits: { maxRetries: 0, frameIntervalMs: 5, requestIdleMs: IDLE_MS } }, {
    ...provider, routes: [{ provider: GATEWAY_PROVIDER, modelId: gwModel.id }],
    authorize: async requested => {
      if (id && 'gateway' in requested && (await runtime.harness.snapshot(LiveDoc, id, ctx))?.compactions?.length) {
        requestsBefore = (await runtime.harness.snapshot(App, id, ctx)).bounds.requests;
        const active = scheduled.filter(entry => !entry.cleared && entry.ms === IDLE_MS);
        assert.ok(active.length >= 1, `expected an active ${IDLE_MS}ms idle timer during authorize`);
        for (const entry of active) entry.fn();
        abortedInAuthorize = true;
      }
      return { ...requested, allowed: true, cwd };
    },
    invoke: async () => ({ status: 'done', result: {} }), frame: async () => {}, timers });
  t.after(() => runtime.close());
  ({ id } = await runtime.create({ ...scope, requestId: 'create' }));

  const origConversation = runtime.harness.conversation.bind(runtime.harness);
  runtime.harness.conversation = async (...args) => {
    if (abortedInAuthorize) conversationCallsAfterAbort++;
    return origConversation(...args);
  };

  const run = async (requestId, content) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };

  let last;
  for (let n = 1; !abortedInAuthorize && n < 40; n++) {
    last = await run(`post-auth-abort-${n}`, filler(n));
    if (!abortedInAuthorize) assert.equal(last.status, 'done');
  }
  assert.equal(abortedInAuthorize, true);
  assert.equal(conversationCallsAfterAbort, 0, 'abort in authorize must throw before crashLoopedRound');
  assert.equal(summaryModelCalls, 0, 'aborted summary must not reach the model provider');
  assert.equal((await runtime.harness.snapshot(App, id, ctx)).bounds.requests, requestsBefore);
  assert.equal(last.status, 'unanswered');
  assert.match((await runtime.harness.snapshot(LiveDoc, id, ctx)).compactionFailure.error, /request_timeout/);
});

test('a summary abort landing after reserve commits still stops before calling the model provider', async t => {
  const cwd = await privateDir('omakase-summary-post-reserve-abort-');
  const gwModel = { id: 'bedrock/claude-sonnet-5-5', reasoning: true, contextWindow: WINDOW, maxTokens: 500,
    cost: { input: 3, output: 15, cacheRead: 0, cacheWrite: 0 } };
  let providerCallsAfterAbort = 0;
  const provider = scriptedProvider(Array.from({ length: 400 }, () => context => {
    if (summarising(context)) return message('SUMMARY: should not run');
    return message('answer');
  }), { provider: GATEWAY_PROVIDER, models: [gwModel] });

  const scheduled = [];
  let nextId = 1;
  const timers = {
    setTimeout(fn, ms) { const entry = { id: nextId++, fn, ms, cleared: false }; scheduled.push(entry); return entry; },
    clearTimeout(entry) { if (entry) entry.cleared = true; }
  };
  const IDLE_MS = 300000;
  let id, runtime, armPostCommitAbort = false, abortedAfterCommit = false;
  for (const method of ['completeSimple', 'streamSimple']) {
    const orig = provider.models[method].bind(provider.models);
    provider.models[method] = (...args) => {
      if (abortedAfterCommit) providerCallsAfterAbort++;
      return orig(...args);
    };
  }
  runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'),
    compaction: { reserveTokens: 1500, keepRecentTokens: 1000, backgroundTokens: 0 },
    limits: { maxRetries: 0, frameIntervalMs: 5, requestIdleMs: IDLE_MS } }, {
    ...provider, routes: [{ provider: GATEWAY_PROVIDER, modelId: gwModel.id }],
    authorize: async requested => {
      if (id && 'gateway' in requested && (await runtime.harness.snapshot(LiveDoc, id, ctx))?.compactions?.length) {
        armPostCommitAbort = true;
      }
      return { ...requested, allowed: true, cwd };
    },
    invoke: async () => ({ status: 'done', result: {} }), frame: async () => {}, timers });
  t.after(() => runtime.close());
  ({ id } = await runtime.create({ ...scope, requestId: 'create' }));

  const origCommit = runtime.harness.commit.bind(runtime.harness);
  runtime.harness.commit = async (...args) => {
    const result = await origCommit(...args);
    if (armPostCommitAbort) {
      armPostCommitAbort = false;
      abortedAfterCommit = true;
      const active = scheduled.filter(entry => !entry.cleared && entry.ms === IDLE_MS);
      assert.ok(active.length >= 1, `expected an active ${IDLE_MS}ms idle timer right after reserve commit`);
      for (const entry of active) entry.fn();
    }
    return result;
  };

  const run = async (requestId, content) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };

  let last;
  for (let n = 1; !abortedAfterCommit && n < 40; n++) {
    last = await run(`post-reserve-abort-${n}`, filler(n));
    if (!abortedAfterCommit) assert.equal(last.status, 'done');
  }
  assert.equal(abortedAfterCommit, true);
  assert.equal(providerCallsAfterAbort, 0, 'preSignal.throwIfAborted() after reserve must stop before calling provider');
  assert.equal(last.status, 'unanswered');
  assert.match((await runtime.harness.snapshot(LiveDoc, id, ctx)).compactionFailure.error, /request_timeout/);
});

test('a summary fallback entered with an already-aborted signal throws before calling reserve', async t => {
  const cwd = await privateDir('omakase-summary-pre-aborted-fallback-');
  let id, runtime, compactionSignal, armClose = false, aborted = false, closePromise, snapshotsAfterAbort = 0;
  const provider = scriptedProvider(Array.from({ length: 20 }, () => context => {
    if (summarising(context)) {
      armClose = true;
      return refusal();
    }
    return message('answer');
  }), { models: MODELS });
  const origStream = provider.models.streamSimple.bind(provider.models);
  provider.models.streamSimple = (model, context, opts) => {
    if (summarising(context) && !compactionSignal) compactionSignal = opts.signal;
    return origStream(model, context, opts);
  };

  runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'),
    compaction: { keepRecentTokens: 1, reserveTokens: 1500, backgroundTokens: 0 },
    limits: { maxRetries: 0, frameIntervalMs: 5 } }, {
    ...provider,
    routes: MODELS.map(m => ({ provider: 'fixture', modelId: m.id })),
    authorize: async requested => ({ ...requested, allowed: true, cwd }),
    invoke: async () => ({ status: 'done', result: {} }), frame: async () => {} });
  t.after(() => closePromise ?? runtime.close());
  ({ id } = await runtime.create({ ...scope, requestId: 'create' }));

  const run = async (requestId, content) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };
  for (const words of ['first', 'second']) assert.equal((await run(words, words)).status, 'done');

  const origSnapshot = runtime.harness.snapshot.bind(runtime.harness);
  runtime.harness.snapshot = async (...args) => {
    if (aborted && args[0] === Admission) snapshotsAfterAbort++;
    return origSnapshot(...args);
  };
  // Close right after refusedUsage commits (between primary refusal and fallback dispatch)
  // and wait until compactionSignal is aborted so fallback enters dispatch already aborted.
  const origCommit = runtime.harness.commit.bind(runtime.harness);
  runtime.harness.commit = async (...args) => {
    const result = await origCommit(...args);
    if (armClose && !aborted) {
      armClose = false;
      closePromise = runtime.close();
      if (!compactionSignal.aborted) {
        await new Promise(resolve => compactionSignal.addEventListener('abort', resolve, { once: true }));
      }
      aborted = true;
    }
    return result;
  };

  await runtime.compact(id, { ...scope, requestId: 'c-1' });
  await eventually(() => Boolean(closePromise));
  await closePromise;
  assert.equal(aborted, true);
  assert.equal(snapshotsAfterAbort, 0, 'opts.signal?.throwIfAborted() must stop fallback before reserve');
});
