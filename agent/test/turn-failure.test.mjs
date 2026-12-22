// A model turn that fails says what failed: the provider's error type and HTTP
// status as this request's own fetch saw them, or the transport's error code,
// and the route. Each one is logged and reported once, grouped by class and
// status, and kept on the failed turn, so a 429, a 529 and a closed socket are
// told apart. Anthropic is stood in for inside this process; nothing retries.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createRuntime } from '../runtime.mjs';
import { createErrorReporter } from '../server.mjs';
import { digest } from '../state.mjs';
import { privateDir } from './processes.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const MODEL = 'anthropic/claude-sonnet-5-5';
const sse = events => events.map(([event, data]) => `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`).join('');
const usage = { input_tokens: 3, output_tokens: 1 };
const refused = (status, type) => () => new Response(JSON.stringify({ type: 'error', error: { type, message: `words from the provider ${status}` } }),
  { status, headers: { 'content-type': 'application/json' } });
const closed = () => Object.assign(new Error('other side closed'), { code: 'UND_ERR_SOCKET' });

function definition() {
  const body = { instructions: 'You are a fixture agent.', model: MODEL, thinkingLevel: 'off', capabilities: [], tools: [] };
  return { ...body, digest: digest(body) };
}

// `respond` answers Anthropic's Messages endpoint; `authorize` may refuse the
// model request's own permission check, as Rails failing would.
async function setup(t, respond, { authorize } = {}) {
  const passThrough = globalThis.fetch;
  let calls = 0;
  globalThis.fetch = async (input, init = {}) => {
    const url = new URL(typeof input === 'string' || input instanceof URL ? input : input.url);
    if (!url.href.startsWith('https://api.anthropic.com/v1/messages')) throw new Error(`unexpected request to ${url.href}`);
    calls++;
    return respond(init, f);
  };
  t.after(() => { globalThis.fetch = passThrough; });
  let f;
  const reported = [];
  const cwd = await privateDir('turn-failure-');
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), anthropicApiKey: 'synthetic-api-key',
    limits: { maxRetries: 0, frameIntervalMs: 5 } }, {
    authorize: async (requested, signal) => {
      if ('gateway' in requested && authorize) await authorize(signal, f);
      return { ...requested, allowed: true, cwd };
    },
    invoke: async () => ({ status: 'done', result: {} }), frame: async () => {},
    logError: (line, fields = {}) => reported.push({ line: String(line), ...fields }) });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create-1' });
  f = { runtime, id, cancel: () => runtime.cancel(id, { ...scope, requestId: 'stop' }) };
  const submitted = await runtime.submit(id, { ...scope, requestId: 'r-1', content: 'hello', definition: definition() });
  const outcome = await (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  const entries = (await runtime.entries(id, scope)).entries;
  const failures = reported.filter(report => report.category === 'model_turn_failed');
  return { status: outcome.status, failure: (await runtime.snapshot(id, scope)).failure,
    turn: entries.filter(entry => entry.role === 'assistant').at(-1), failures, calls: () => calls };
}

const fields = ({ errorClass, errorStatus, route }) => ({ errorClass, errorStatus, route });

test('a 429, a 529 and a 401 each fail their turn with the provider\'s type, its status and the route', async t => {
  const cases = [[429, 'rate_limit_error', 'rate_limited'], [529, 'overloaded_error', 'model_error'], [401, 'authentication_error', 'model_error']];
  const lines = [];
  for (const [status, type, failure] of cases) {
    await t.test(`HTTP ${status}`, async t => {
      const f = await setup(t, refused(status, type));
      assert.equal(f.status, 'unanswered');
      assert.equal(f.calls(), 1, 'sent once: nothing retries');
      assert.deepEqual(f.failure, { reason: failure }, 'the reason Rails reads is unchanged');
      assert.deepEqual(fields(f.turn), { errorClass: type, errorStatus: status, route: MODEL });
      assert.equal(f.failures.length, 1, 'reported once');
      const [report] = f.failures;
      assert.equal(report.class, type);
      assert.equal(report.status, status);
      assert.match(report.line, new RegExp(`class=${type} status=${status} route=${MODEL}`));
      assert.doesNotMatch(report.line, /words from the provider/, 'never the provider\'s words');
      assert.match(f.turn.errorMessage, new RegExp(`^${status} `), 'the provider\'s message, which Durable classes, is left as it was');
      lines.push(report.line);
    });
  }
  assert.equal(new Set(lines).size, cases.length, 'each reads differently');
});

test('a socket closed before the answer starts fails its turn with the transport\'s code and no status', async t => {
  const f = await setup(t, () => { throw new TypeError('fetch failed', { cause: closed() }); });
  assert.equal(f.status, 'unanswered');
  assert.deepEqual(fields(f.turn), { errorClass: 'UND_ERR_SOCKET', errorStatus: undefined, route: MODEL });
  assert.equal(f.failures.length, 1);
  assert.equal(f.failures[0].class, 'UND_ERR_SOCKET');
  assert.equal(f.failures[0].status, undefined);
  assert.match(f.failures[0].line, new RegExp(`class=UND_ERR_SOCKET status=none route=${MODEL}`));
});

test('a socket closed in the middle of an answer fails its turn with the transport\'s code, not its 200', async t => {
  const f = await setup(t, () => {
    const start = new TextEncoder().encode(sse([['message_start', { type: 'message_start', message: { id: 'msg_1', type: 'message',
      role: 'assistant', model: 'claude-sonnet-5-5', content: [], stop_reason: null, usage } }]]));
    let sent = false;
    const body = new ReadableStream({ pull(controller) {
      if (sent) return controller.error(closed());
      sent = true;
      controller.enqueue(start);
    } });
    return new Response(body, { headers: { 'content-type': 'text/event-stream' } });
  });
  assert.equal(f.status, 'unanswered');
  assert.deepEqual(fields(f.turn), { errorClass: 'UND_ERR_SOCKET', errorStatus: undefined, route: MODEL });
  assert.equal(f.failures.length, 1);
  assert.match(f.failures[0].line, /class=UND_ERR_SOCKET status=none/);
});

test('a model request whose own check fails at Rails is reported with that failure and its status', async t => {
  const f = await setup(t, refused(500, 'api_error'), {
    authorize: async () => { throw Object.assign(new Error('rails_callback_failed: HTTP 503'), { status: 503 }); } });
  assert.equal(f.status, 'unanswered');
  assert.equal(f.calls(), 0, 'never sent');
  assert.deepEqual(f.failure, { reason: 'model_error' });
  assert.deepEqual(fields(f.turn), { errorClass: 'rails_callback_failed', errorStatus: 503, route: MODEL });
  assert.equal(f.failures.length, 1);
  assert.match(f.failures[0].line, new RegExp(`class=rails_callback_failed status=503 route=${MODEL}`));
});

test('a paused agent\'s refused request is not a failure to report', async t => {
  const f = await setup(t, refused(500, 'api_error'), { authorize: async () => { throw new Error('paused_by_owner'); } });
  assert.equal(f.status, 'unanswered');
  assert.deepEqual(f.failures, []);
  assert.deepEqual(fields(f.turn), { errorClass: undefined, errorStatus: undefined, route: undefined });
});

// The conversation stopped: while the provider answered, or while Rails checked the request.
test('a turn the person stopped is no failure to report, wherever it was stopped', async t => {
  const answering = await setup(t, (init, f) => {
    const body = new ReadableStream({ pull: controller => new Promise(() => {
      init.signal?.addEventListener('abort', () => controller.error(init.signal.reason), { once: true });
      void f.cancel();
    }) });
    return new Response(body, { headers: { 'content-type': 'text/event-stream' } });
  });
  assert.equal(answering.calls(), 1);
  assert.deepEqual(answering.failures, []);
  const checking = await setup(t, refused(500, 'api_error'), { authorize: (signal, f) => new Promise((resolve, reject) => {
    signal.addEventListener('abort', () => reject(signal.reason), { once: true });
    void f.cancel();
  }) });
  assert.equal(checking.calls(), 0);
  assert.deepEqual(checking.failures, []);
});

test('the reporter sends a report\'s class and status as their own fields, and only those', async () => {
  const sent = [];
  const report = createErrorReporter({ reportError: async data => sent.push(data), log: () => {} });
  report('sidecar: ERROR: model turn failed', { category: 'model_turn_failed', class: 'overloaded_error', status: 529, other: 'x' });
  report('sidecar: ERROR: something', { category: 'claude_route_refused' });
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(sent, [
    { category: 'model_turn_failed', message: 'sidecar: ERROR: model turn failed', class: 'overloaded_error', status: 529 },
    { category: 'claude_route_refused', message: 'sidecar: ERROR: something' }]);
});
