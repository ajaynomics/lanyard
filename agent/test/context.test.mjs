// Summarising at 180,000 tokens, /compact, the
// history as pi's session file, and the agent's notes file. Scripted models and
// local fixtures only.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { writeFile, symlink, mkdir } from 'node:fs/promises';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { AssistantMessageEventStream } from '@earendil-works/pi-ai';
import { createModels, createProvider } from '@earendil-works/pi-ai/models';
import { LiveDoc } from '@earendil-works/pi-durable';
import { createRuntime, compactionOverride, compactAtOf, compactAtTokens, failureReason, entryView, DEFAULT_COMPACTION, COMPACT_AT_TOKENS } from '../runtime.mjs';
import { createServer } from '../server.mjs';
import { sessionFile } from '../session-file.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall } from './scripted-provider.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { eventually, privateDir } from './processes.mjs';
import { countConfigures } from './count-configures.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const SUMMARISER = 'context summarization assistant';
const summarising = context => JSON.stringify(context.messages).includes(SUMMARISER);

async function setup(t, responses, { config = {}, model, deps = {} } = {}) {
  const cwd = await privateDir('omakase-context-');
  const provider = scriptedProvider(responses, model ? { model } : {});
  const frames = [];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { maxRetries: 0, frameIntervalMs: 5 }, ...config }, {
    ...provider, authorize: async requested => ({ ...requested, allowed: requested.actorId === 'alice' && requested.workspaceId === 'one', cwd }),
    invoke: async () => ({ status: 'done', result: {} }), frame: async payload => { frames.push(payload); }, ...deps });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const run = async (requestId, content = requestId, extra = {}) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content, ...extra });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };
  return { cwd, runtime, id, provider, run, frames };
}

// ---- 15: compaction at 180,000 tokens ----------------------------------------------------------

test('a large window blocks at 180,000 tokens; a background summary starts about 147k; a small window keeps Durable\'s reserve', () => {
  const blockAt = window => window - (compactionOverride(window, DEFAULT_COMPACTION)?.reserveTokens ?? DEFAULT_COMPACTION.reserveTokens);
  assert.equal(COMPACT_AT_TOKENS, 180000);
  assert.deepEqual(compactionOverride(1048576, DEFAULT_COMPACTION), { reserveTokens: 868576 });
  assert.equal(blockAt(1048576), 180000);
  assert.equal(blockAt(1048576) - DEFAULT_COMPACTION.backgroundTokens, 147232);
  assert.deepEqual(compactionOverride(400000, DEFAULT_COMPACTION), { reserveTokens: 220000 });
  // A 200k window now blocks at 180,000 too, not at Durable's 183,616.
  assert.deepEqual(compactionOverride(200000, DEFAULT_COMPACTION), { reserveTokens: 20000 });
  assert.equal(blockAt(200000), 180000);
  assert.equal(compactionOverride(128000, DEFAULT_COMPACTION), undefined);
  assert.equal(blockAt(128000), 111616);
  // pi-ai's Claude 5.5 windows are 1,000,000 tokens.
  assert.deepEqual(compactionOverride(1000000, DEFAULT_COMPACTION), { reserveTokens: 820000 });
  assert.deepEqual([1048576, 400000, 200000, 128000].map(window => compactAtOf(window, DEFAULT_COMPACTION)), [180000, 180000, 180000, 111616]);
  assert.equal(compactAtOf(1048576, { ...DEFAULT_COMPACTION, enabled: false }), null);
  assert.equal(compactAtOf(1048576, DEFAULT_COMPACTION, 100000), 100000);
  assert.equal(compactAtTokens('google-ai-ultra/gemini-4-neon'), 458752);
  assert.equal(compactAtTokens({ provider: 'google-ai-ultra', modelId: 'gemini-4-neon' }), 458752);
  assert.equal(compactAtTokens('anthropic/claude-opus-5-5'), 180000);
  assert.equal(compactAtTokens('google-ai-ultra/gemini-4-neon', 100000), 100000);
});

test('one rule: every Claude model on the install\'s own plan or key whose window holds 458,752 tokens summarises there; a smaller one, and Haiku on the key, stay at 180,000', () => {
  for (const model of ['anthropic/claude-opus-5-6', 'anthropic/claude-haiku-5-5', 'anthropic-api/claude-sonnet-5-6', 'anthropic/claude-made-up-9'])
    assert.equal(compactAtTokens(model, undefined, 1000000), 458752, model);
  // Haiku 5.5's price is five times higher above 100,000 tokens: on the key, that is paid by use.
  assert.equal(compactAtTokens('anthropic-api/claude-haiku-5-5', undefined, 1000000), 180000);
  for (const window of [200000, 458752]) assert.equal(compactAtTokens('anthropic/claude-haiku-4-5', undefined, window), 180000, `${window}`);
  for (const model of ['gateway/bedrock/claude-opus-5-5', 'own-gateway/claude-opus-5-6', 'openai-codex/gpt-6.2-sol']) assert.equal(compactAtTokens(model, undefined, 1000000), 180000, model);
  assert.equal(compactAtTokens('anthropic/claude-opus-5-6', 100000, 1000000), 100000, 'a set limit wins');
});

test('on a customer\'s own Claude: Opus 5.6 at 300,000, every other model not listed at 180,000; a set limit wins', () => {
  assert.equal(compactAtTokens('anthropic/claude-opus-5-6'), 300000);
  assert.equal(compactAtTokens({ provider: 'anthropic', modelId: 'claude-opus-5-6' }), 300000);
  for (const model of ['own-gateway/claude-opus-5-6', 'own-gateway/anthropic/claude-opus-5-6', 'gateway/claude-opus-5-6', 'anthropic-api/claude-opus-5-6',
    'anthropic/claude-sonnet-5-6', 'anthropic/claude-opus-5-5', 'google-ai-ultra/gemini-4-hydrogen']) assert.equal(compactAtTokens(model), 180000, model);
  for (const configured of [100000, 400000]) assert.equal(compactAtTokens('anthropic/claude-opus-5-6', configured), configured);
});

test('the harness runs each route\'s override, and GET /v1/models says where each model summarises', async t => {
  const f = await setup(t, [], { model: { contextWindow: 1048576 } });
  assert.deepEqual(f.runtime.compaction.modelOverrides, { 'fixture/scripted': { reserveTokens: 868576 } });
  assert.equal(f.runtime.compaction.backgroundTokens, 32768);
  assert.equal(f.runtime.catalogue().models[0].compactAt, 180000);
  const small = await setup(t, [], { model: { contextWindow: 128000 } });
  assert.deepEqual(small.runtime.compaction.modelOverrides, {});
  assert.equal(small.runtime.catalogue().models[0].compactAt, 111616);
  await assert.rejects(setup(t, [], { config: { compactAtTokens: 12.5 } }), /invalid_compact_at/);
});

// The default threshold on the real case: Claude 5.5's 1,000,000-token window,
// and a thread of many turns, each answer about 19k tokens.
test('a thread past 180,000 tokens is summarised before its next request, which reads the summary and the recent answers; one under it is not', async t => {
  for (const [turns, summarised] of [[10, true], [7, false]]) {
    const seen = [];
    // About four characters a token, as the scripted model and Durable both count.
    const step = context => {
      seen.push(context);
      if (summarising(context)) return message('SUMMARY: earlier answers');
      const answered = seen.filter(asked => !summarising(asked)).length - 1;
      return message(answered < turns ? `answer-${answered} `.repeat(8400) : 'done');
    };
    const f = await setup(t, Array(turns + 3).fill(step), { model: { contextWindow: 1000000 } });
    for (let turn = 0; turn < turns; turn++) assert.equal((await f.run(`question-${turn}`)).status, 'done');
    assert.equal((await f.run('last question')).status, 'done');
    const next = JSON.stringify(seen.at(-1).messages);
    const label = `${turns} turns`;
    assert.equal(next.includes('compacted into the following summary'), summarised, `${label}: the next request starts from a summary`);
    assert.equal(next.includes('answer-0 '), !summarised, `${label}: the next request rereads the oldest answer`);
    assert.ok(next.includes(`answer-${turns - 1} `), `${label}: the newest answer is kept`);
    assert.match(next, /last question/);
    assert.equal(seen.some(summarising), summarised, `${label}: a summary was asked for`);
  }
});

test('every Claude route the sidecar serves, subscription and API key alike, blocks at 458,752, but one with a 200,000 window at 180,000, and the gateway\'s at 180,000', async t => {
  const cwd = await privateDir('omakase-context-routes-');
  const server = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: 'synthetic-sidecar-token-123', railsToken: 'different-rails-token',
    claudeSubscription: { file: join(cwd, 'claude.json'), vaultKey: 'a'.repeat(64), environment: 'test' },
    googleAiUltraClientId: 'made-up-client.example.test', googleAiUltraClientSecret: 'made-up-client-secret',
    gatewayUrl: 'https://gateway.example.test', gatewayKey: 'made-up-gateway-key' },
  { authorize: async requested => ({ ...requested, allowed: true, cwd }), invoke: async () => ({ status: 'done', result: {} }) });
  t.after(() => server.close());
  const { modelOverrides } = server.runtime.compaction;
  for (const provider of ['anthropic', 'anthropic-api']) {
    assert.deepEqual(modelOverrides[`${provider}/claude-opus-5-5`], { reserveTokens: 541248 }, provider);
    assert.deepEqual(modelOverrides[`${provider}/claude-sonnet-5-5`], { reserveTokens: 541248 }, provider);
    assert.deepEqual(modelOverrides[`${provider}/claude-haiku-4-5`], { reserveTokens: 20000 }, provider);
  }
  const models = server.runtime.catalogue().models, views = Object.fromEntries(models.map(model => [model.id, model.compactAt]));
  const claude = models.filter(model => /^anthropic(-api)?\//.test(model.id));
  assert.ok(claude.length > 30);
  for (const model of claude) assert.equal(model.compactAt, model.contextWindow === 1000000 && model.id !== 'anthropic-api/claude-haiku-5-5' ? 458752 : 180000, model.id);
  // What Rails' context meter reads is where the harness blocks, on the install's own Claude and on a customer's.
  assert.deepEqual(modelOverrides['anthropic/claude-opus-5-6'], { reserveTokens: 541248 });
  const own = Object.fromEntries(models.map(model => [model.id, model.ownClaudeCompactAt]));
  assert.deepEqual([own['anthropic/claude-opus-5-6'], own['anthropic/claude-opus-5-5'], own['anthropic-api/claude-opus-5-6'], own['anthropic/claude-haiku-4-5']], [300000, 180000, 180000, 180000]);
  assert.equal(views['gateway/bedrock/claude-opus-5-5'], 180000);
  assert.deepEqual(modelOverrides['google-ai-ultra/gemini-4-neon'], { reserveTokens: 589824 });
  assert.equal(views['google-ai-ultra/gemini-4-neon'], 458752);
  assert.deepEqual(modelOverrides['google-ai-ultra/gemini-4-hydrogen'], { reserveTokens: 868576 });
  assert.equal(views['google-ai-ultra/gemini-4-hydrogen'], 180000);
});

test('gemini-4-neon and a large Claude model auto-compact at 458,752 tokens (not 458,751); a small Claude model, and any on a customer\'s own plan, key or gateway, where they did', async t => {
  const cases = [
    { provider: 'google-ai-ultra', modelId: 'gemini-4-neon', contextWindow: 1048576, tokens: 180000, compacted: false },
    { provider: 'google-ai-ultra', modelId: 'gemini-4-neon', contextWindow: 1048576, tokens: 458751, compacted: false },
    { provider: 'google-ai-ultra', modelId: 'gemini-4-neon', contextWindow: 1048576, tokens: 458752, compacted: true },
    { provider: 'anthropic', modelId: 'claude-opus-5-6', contextWindow: 1000000, tokens: 458751, compacted: false },
    { provider: 'anthropic', modelId: 'claude-opus-5-6', contextWindow: 1000000, tokens: 458752, compacted: true },
    { provider: 'anthropic', modelId: 'claude-haiku-4-5', contextWindow: 200000, tokens: 179999, compacted: false },
    { provider: 'anthropic', modelId: 'claude-haiku-4-5', contextWindow: 200000, tokens: 180000, compacted: true },
    // Rails says when the agent's Claude calls run on a customer's own plan, key or gateway (Agent#definition).
    { provider: 'anthropic', modelId: 'claude-opus-5-5', contextWindow: 1000000, tokens: 179999, compacted: false, ownClaude: true },
    { provider: 'anthropic', modelId: 'claude-opus-5-5', contextWindow: 1000000, tokens: 180000, compacted: true, ownClaude: true },
    { provider: 'anthropic', modelId: 'claude-opus-5-6', contextWindow: 1000000, tokens: 299999, compacted: false, ownClaude: true },
    { provider: 'anthropic', modelId: 'claude-opus-5-6', contextWindow: 1000000, tokens: 300000, compacted: true, ownClaude: true },
    // Said too of an agent on GPT or Gemini whose helpers may run on that Claude: its own limit is its model's.
    { provider: 'google-ai-ultra', modelId: 'gemini-4-neon', contextWindow: 1048576, tokens: 458751, compacted: false, ownClaude: true, helper: 'anthropic/claude-opus-5-5' },
    { provider: 'google-ai-ultra', modelId: 'gemini-4-neon', contextWindow: 1048576, tokens: 458752, compacted: true, ownClaude: true, helper: 'anthropic/claude-opus-5-5' },
    { provider: 'openai-codex', modelId: 'gpt-6.2-sol', contextWindow: 500000, tokens: 179999, compacted: false, ownClaude: true, helper: 'anthropic/claude-opus-5-5' },
    { provider: 'openai-codex', modelId: 'gpt-6.2-sol', contextWindow: 500000, tokens: 180000, compacted: true, ownClaude: true, helper: 'anthropic/claude-opus-5-5' },
  ];
  for (const { provider, modelId, contextWindow, tokens, compacted, ownClaude, helper } of cases) {
    const cwd = await privateDir('omakase-context-model-');
    const seen = [];
    const dispatch = (model, context) => {
      const stream = new AssistantMessageEventStream();
      queueMicrotask(() => {
        seen.push(context);
        const base = summarising(context) ? message('SUMMARY: earlier') : message(seen.length === 1 ? 'first reply' : seen.length === 2 ? 'second reply' : 'done');
        const usage = seen.length === 2 ? { input: tokens, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: tokens, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } } : base.usage;
        const reply = { ...base, api: `fixture-${provider}`, provider, model: model.id, usage, timestamp: Date.now() };
        stream.push({ type: 'start', partial: reply });
        stream.push({ type: 'done', reason: 'stop', message: reply });
        stream.end(reply);
      });
      return stream;
    };
    const api = { id: `fixture-${provider}`, stream: dispatch, streamSimple: dispatch };
    const models = createModels();
    const offer = (provider, modelId, contextWindow) => models.setProvider(createProvider({ id: provider, name: provider, baseUrl: 'http://127.0.0.1:9', api, auth: { apiKey: { resolve: () => ({ auth: {}, source: 'fixture' }) } },
      models: [{ id: modelId, name: modelId, provider, api: api.id, reasoning: true, input: ['text'], cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow, maxTokens: 8192 }] }));
    offer(provider, modelId, contextWindow);
    const routes = [{ provider, modelId }];
    if (helper) { offer(...helper.split('/'), 1000000); routes.push({ provider: 'anthropic', modelId: 'claude-opus-5-5' }); }
    const runtime = await createRuntime(
      { storePath: join(cwd, 'state.sqlite'), limits: { maxRetries: 0, frameIntervalMs: 5 }, compaction: { backgroundTokens: 0, keepRecentTokens: 1 } },
      { models, model: { provider, modelId }, routes, authorize: async requested => ({ ...requested, allowed: true, cwd }), invoke: async () => ({ status: 'done', result: {} }) });
    t.after(() => runtime.close());
    const { id } = await runtime.create({ ...scope, requestId: 'create' });
    const run = async (requestId, content) => (await runtime.harness.submission((await runtime.submit(id, { ...scope, requestId, content,
      definition: definition({ model: `${provider}/${modelId}`, tools: [], capabilities: [], ownClaude,
        ...(helper ? { helperModels: [{ id: helper, name: 'Helper', label: 'Helper' }] } : {}) }) })).id, ctx)).wait(ctx);
    assert.equal((await run('turn-1', 'first question')).status, 'done');
    assert.equal((await run('turn-2', 'second question')).status, 'done');
    const label = `${provider}/${modelId} at ${tokens}${ownClaude ? ', their own' : ''}`;
    const measured = (await (await runtime.harness.conversation(id, ctx)).context(ctx)).messages.at(-1).usage.totalTokens;
    assert.equal(measured, tokens, `${label}: exact measured context`);
    assert.equal((await run('turn-3', 'x')).status, 'done');
    assert.equal(seen.some(summarising), compacted, `${label}: compacted`);
    if (helper) assert.deepEqual((await (await runtime.harness.conversation(id, ctx)).agent(ctx)).compaction, { modelOverrides: { [helper]: { reserveTokens: 820000 } } }, `${label}: only its helpers' Claude`);
  }
});

test('a customer\'s own Claude keeps its limit for its helpers and copies too, and leaves it when their sign-in goes', async t => {
  const model = 'anthropic/claude-opus-5-5', own = { modelOverrides: { [model]: { reserveTokens: 820000 } } };
  let helper;
  const { models } = scriptedProvider([message('one'), message(fauxToolCall('subagent', { task: 'look' }, { id: 'help' }), { stopReason: 'toolUse' }), message('found'),
    context => { helper = context.messages.at(-1).details.conversationId; return message('two'); }, message('three')],
    { provider: 'anthropic', model: { id: 'claude-opus-5-5', contextWindow: 1000000 } });
  const f = await setup(t, [], { deps: { models, model: { provider: 'anthropic', modelId: 'claude-opus-5-5' } } });
  const kept = async id => (await (await f.runtime.harness.conversation(id, ctx)).agent(ctx)).compaction;
  const say = (requestId, ownClaude) => f.run(requestId, requestId, { definition: definition({ model, tools: [], capabilities: ['subagents'], ownClaude }) });
  assert.equal((await say('on the install\'s')).status, 'done');
  assert.equal(await kept(f.id), undefined);
  assert.equal((await say('on her own plan', true)).status, 'done');
  assert.deepEqual(await kept(f.id), own);
  assert.deepEqual(await kept(helper), own);
  const at = (await (await f.runtime.harness.conversation(f.id, ctx)).entries({ order: 'descending' }, 1, undefined, ctx)).items[0].id;
  assert.deepEqual(await kept((await f.runtime.fork(f.id, { ...scope, requestId: 'copy', at })).id), own);
  assert.equal((await say('hers removed')).status, 'done');
  assert.equal(await kept(f.id), undefined);
  for (const ownClaude of [false, 'yes']) await assert.rejects(say(`bad ${ownClaude}`, ownClaude), /invalid_definition/);
});

test('/compact is repeatable by request id, refuses changed or overlong instructions, and passes the instructions to the summary', async t => {
  const seen = [];
  const f = await setup(t, [message('one'), message('two'), context => { seen.push(JSON.stringify(context.messages)); return message('SUMMARY: numbers'); }],
    { config: { compaction: { keepRecentTokens: 1 } } });
  for (const words of ['first', 'second']) assert.equal((await f.run(words)).status, 'done');
  const input = { ...scope, requestId: 'c-1', instructions: 'Keep the numbers' };
  const first = await f.runtime.compact(f.id, input);
  assert.deepEqual(await f.runtime.compact(f.id, input), first);
  await assert.rejects(f.runtime.compact(f.id, { ...input, instructions: 'Keep the words' }), /request_conflict/);
  await assert.rejects(f.runtime.compact(f.id, { ...input, requestId: 'c-2', instructions: 'x'.repeat(4097) }), /invalid_instructions/);
  await assert.rejects(f.runtime.compact(f.id, { ...input, actorId: 'bob' }), /not_found/);
  await eventually(async () => (await f.runtime.entries(f.id, scope)).entries.some(entry => entry.role === 'summary'));
  assert.equal(seen.length, 1);
  assert.match(seen[0], /Keep the numbers/);
  const view = await f.runtime.snapshot(f.id, scope);
  assert.deepEqual([view.compaction, view.compactionFailed], [null, null]);
});

test('/compact asked twice at once, as a retry after a timeout would, makes one summary', async t => {
  const seen = [];
  const summary = context => { seen.push(context); return message('SUMMARY: numbers'); };
  const f = await setup(t, [message('one'), message('two'), summary, summary], { config: { compaction: { keepRecentTokens: 1 } } });
  for (const words of ['first', 'second']) assert.equal((await f.run(words)).status, 'done');
  const input = { ...scope, requestId: 'c-1' };
  const [first, again] = await Promise.all([f.runtime.compact(f.id, input), f.runtime.compact(f.id, input)]);
  assert.deepEqual(again, first);
  await eventually(async () => (await f.runtime.entries(f.id, scope)).entries.some(entry => entry.role === 'summary'));
  await eventually(async () => (await f.runtime.harness.inspect(ctx)).tasks.length === 0 &&
    (await f.runtime.snapshot(f.id, scope)).compaction === null);
  assert.equal(seen.length, 1);
});

test('frames say a summary is running, then that it failed, without the provider\'s words', async t => {
  let release;
  const held = new Promise(resolve => { release = resolve; });
  const f = await setup(t, [message('one'), message('two'), async () => {
    await held;
    return message('', { stopReason: 'error', errorMessage: 'provider secret words' });
  }], { config: { compaction: { keepRecentTokens: 1 } } });
  for (const words of ['first', 'second']) assert.equal((await f.run(words)).status, 'done');
  await f.runtime.compact(f.id, { ...scope, requestId: 'c-1' });
  await eventually(() => f.frames.some(frame => frame.compaction?.trigger === 'manual'));
  assert.equal((await f.runtime.snapshot(f.id, scope)).compaction.trigger, 'manual');
  release();
  await eventually(() => f.frames.some(frame => frame.compactionFailed?.trigger === 'manual' && frame.compaction === null));
  const failed = f.frames.findLast(frame => frame.compactionFailed);
  assert.equal(failed.busy, false);
  assert.deepEqual(failed.compactionFailed, { trigger: 'manual' });
  assert.doesNotMatch(JSON.stringify(f.frames), /provider secret words/);
  assert.match((await f.runtime.harness.snapshot(LiveDoc, f.id, ctx)).compactionFailure.error, /provider secret words/);
  const view = await f.runtime.snapshot(f.id, scope);
  assert.deepEqual(view.compactionFailed, { trigger: 'manual' });
  assert.doesNotMatch(JSON.stringify(view), /provider secret words/);
  // A request that waited for a summary that failed.
  assert.equal(failureReason({ reason: 'model_error', detail: 'Compaction failed: 429 rate limited' }), 'compaction_failed');
  assert.equal(failureReason({ reason: 'model_error', detail: '429 rate limited' }), 'rate_limited');
});

test('POST /v1/conversations/:id/compactions answers 202 with the id, 409 and 422 as the contract says', async t => {
  const cwd = await privateDir('omakase-context-http-');
  const provider = scriptedProvider([message('one'), message('SUMMARY')]);
  const server = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: 'synthetic-sidecar-token-123', railsToken: 'different-rails-token' },
    { ...provider, authorize: async requested => ({ ...requested, allowed: true, cwd }), invoke: async () => ({ status: 'done', result: {} }) });
  t.after(() => server.close());
  const { port } = await server.listen(0);
  const { id } = await server.runtime.create({ ...scope, requestId: 'create' });
  const post = body => fetch(`http://127.0.0.1:${port}/v1/conversations/${id}/compactions`, { method: 'POST',
    headers: { authorization: 'Bearer synthetic-sidecar-token-123', 'content-type': 'application/json' }, body: JSON.stringify({ ...scope, ...body }) });
  const first = await post({ requestId: 'c-1' });
  assert.equal(first.status, 202);
  const answer = await first.json();
  assert.equal(typeof answer.id, 'string');
  assert.deepEqual(await (await post({ requestId: 'c-1' })).json(), answer);
  assert.equal((await post({ requestId: 'c-1', instructions: 'other' })).status, 409);
  const long = await post({ requestId: 'c-2', instructions: 'x'.repeat(4097) });
  assert.deepEqual([long.status, await long.json()], [422, { error: 'invalid_instructions' }]);
});

test('a reply says when its request began and which model ran it, for telling a prompt cache miss', () => {
  const usage = { input: 10, output: 5, cacheRead: 9000, cacheWrite: 20, totalTokens: 9035, cost: { total: 0 } };
  const [reply] = entryView({ id: 7, kind: 'pi.assistant', model: [{ role: 'assistant', content: [{ type: 'text', text: 'Hi' }],
    provider: 'anthropic', model: 'claude-haiku-5-5', usage, stopReason: 'stop', timestamp: 1730000000000 }] });
  assert.equal(reply.at, 1730000000000);
  assert.equal(reply.model, 'anthropic/claude-haiku-5-5');
  assert.equal(reply.usage.cacheRead, 9000);
  const [person] = entryView({ id: 8, kind: 'pi.user', model: [{ role: 'user', content: 'Hello', timestamp: 1730000001000 }] });
  assert.equal(person.at, undefined);
});

test('only a reply that ended properly is marked finished: one stopped, cut off or failed, or that calls a tool, is not', () => {
  const view = stopReason => entryView({ id: 11, kind: 'pi.assistant', model: [{ role: 'assistant', content: [{ type: 'text', text: 'Your chequing' }], ...(stopReason ? { stopReason } : {}) }] })[0];
  assert.equal(view('stop').finished, true);
  for (const why of ['aborted', 'length', 'deferred', 'error', 'toolUse', undefined]) assert.equal('finished' in view(why), false, why);
  assert.equal('finished' in entryView({ id: 12, kind: 'pi.user', model: [{ role: 'user', content: 'Hello' }] })[0], false);
});

test('a failed reply carries why: the kind of failure, as the run is classed, and a short message', () => {
  const failed = errorMessage => entryView({ id: 9, kind: 'pi.assistant', model: [{ role: 'assistant', content: [],
    provider: 'anthropic', model: 'claude-haiku-5-5', stopReason: 'error', errorMessage, timestamp: 1730000000000 }] })[0];
  const dry = failed('429 rate_limit_error: usage limit reached');
  assert.equal(dry.isError, true);
  assert.equal(dry.content, '');
  assert.equal(dry.failure, failureReason({ reason: 'model_error', detail: '429 rate_limit_error: usage limit reached' }));
  assert.equal(dry.failure, 'rate_limited');
  assert.equal(dry.errorMessage, '429 rate_limit_error: usage limit reached');
  assert.equal(failed('x'.repeat(5000)).errorMessage.length, 200, 'a provider\'s long words are cut short');
  const [reply] = entryView({ id: 10, kind: 'pi.assistant', model: [{ role: 'assistant', content: [{ type: 'text', text: 'Hi' }], stopReason: 'stop' }] });
  assert.equal('failure' in reply || 'errorMessage' in reply, false, 'a reply that answered carries neither');
});

// ---- 16: the history as pi's session file ---------------------------------------------------------

const PIXEL = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

test('the session file: a v3 header, the name, the instructions, the model, then one linear chain', async () => {
  const usage = { input: 10, output: 5, cacheRead: 0, cacheWrite: 0, totalTokens: 1500, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
  const entries = [
    { id: 1, kind: 'pi.system', model: [{ role: 'system', content: '', sections: { omakase: 'x' }, timestamp: 1000 }] },
    { id: 2, kind: 'pi.user', model: [{ role: 'user', content: [{ type: 'text', text: 'Look' }, { type: 'image', data: PIXEL, mimeType: 'image/png' }], timestamp: 2000 }] },
    { id: 3, kind: 'pi.assistant', model: [{ role: 'assistant', content: [
      { type: 'thinking', thinking: 'Hmm', thinkingSignature: 'opaque-signature' },
      { type: 'thinking', thinking: '', thinkingSignature: 'opaque-redacted', redacted: true },
      { type: 'toolCall', id: 'call_1', name: 'note', arguments: { key: 'k' } }], api: 'x', provider: 'fixture', model: 'scripted', usage, stopReason: 'toolUse', timestamp: 3000 }] },
    { id: 4, kind: 'pi.tool-result', model: [{ role: 'toolResult', toolCallId: 'call_1', toolName: 'note', content: [{ type: 'text', text: 'saved' }], isError: false, timestamp: 4000 }] },
    { id: 5, kind: 'pi.compaction', head: 3, model: [{ role: 'user', content: [{ type: 'text',
      text: 'The conversation history before this point was compacted into the following summary:\n\n<summary>\nThey looked at a picture.\n</summary>' }], timestamp: 5000 }] },
    { id: 6, kind: 'pi.user', model: [{ role: 'user', content: 'And now?', timestamp: 6000 }] }
  ];
  const lines = await Array.fromAsync(sessionFile(entries, { id: 'session-1', title: 'Plan a trip', instructions: 'Be brief.', model: { provider: 'fixture', modelId: 'scripted' } }));
  assert.deepEqual(lines[0], { type: 'session', version: 3, id: 'session-1', timestamp: new Date(1000).toISOString(), cwd: '.' });
  assert.deepEqual(lines.slice(1).map(line => line.type), ['session_info', 'message', 'model_change', 'message', 'message', 'message', 'compaction', 'message']);
  assert.equal(lines[1].name, 'Plan a trip');
  assert.deepEqual(lines[2].message, { role: 'system', content: 'Be brief.', timestamp: 1000 });
  assert.deepEqual([lines[3].provider, lines[3].modelId], ['fixture', 'scripted']);
  // One chain, each line's parent the line before it.
  lines.slice(1).forEach((line, index) => assert.equal(line.parentId, index === 0 ? null : lines[index].id));
  assert.equal(new Set(lines.slice(1).map(line => line.id)).size, lines.length - 1);
  const [person, reply, result, summary] = lines.slice(4);
  assert.deepEqual(person.message.content[1], { type: 'image', data: PIXEL, mimeType: 'image/png' });
  assert.deepEqual(reply.message.content, [{ type: 'thinking', thinking: 'Hmm' }, { type: 'toolCall', id: 'call_1', name: 'note', arguments: { key: 'k' } }]);
  assert.equal(reply.message.usage.totalTokens, 1500);
  assert.doesNotMatch(JSON.stringify(lines), /opaque/);
  assert.deepEqual([result.message.role, result.message.toolCallId], ['toolResult', 'call_1']);
  assert.deepEqual([summary.summary, summary.firstKeptEntryId, summary.tokensBefore], ['They looked at a picture.', reply.id, 1500]);
  assert.deepEqual(summary.systemMessage, { role: 'system', content: 'Be brief.', timestamp: 1000 });
  assert.equal(new Date(summary.timestamp).getTime(), 5000);
});

test('GET /v1/conversations/:id/export streams the history, pictures, calls and summaries included; a branch carries its parent\'s', async t => {
  const cwd = await privateDir('omakase-context-export-');
  const provider = scriptedProvider([message([fauxToolCall('note', { key: 'k' })], { stopReason: 'toolUse' }), message('Saved.'), message('Second.'),
    context => summarising(context) ? message('SUMMARY: a note was saved.') : message('Third.'), message('Fourth.')]);
  const rails = railsStandIn();
  const server = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: 'synthetic-sidecar-token-123', railsToken: 'different-rails-token',
    compaction: { keepRecentTokens: 1 } },
  { ...provider, authorize: async requested => ({ ...requested, allowed: requested.actorId === 'alice', cwd }), invoke: rails.invoke });
  t.after(() => server.close());
  const { port } = await server.listen(0);
  const { runtime } = server;
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const agentDefinition = definition({ instructions: 'You keep notes.' });
  const send = async (requestId, content) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content, definition: agentDefinition });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };
  assert.equal((await send('one', [{ type: 'text', text: 'Note this' }, { type: 'image', data: PIXEL, mimeType: 'image/png' }])).status, 'done');
  assert.equal((await send('two', 'Again')).status, 'done');
  await runtime.compact(id, { ...scope, requestId: 'c-1' });
  await eventually(async () => (await runtime.entries(id, scope)).entries.some(entry => entry.role === 'summary'));
  const download = async (conversation, query = '&title=Notes%20%E2%9C%93', actor = 'alice') => {
    const response = await fetch(`http://127.0.0.1:${port}/v1/conversations/${conversation}/export?actorId=${actor}&workspaceId=one${query}`,
      { headers: { authorization: 'Bearer synthetic-sidecar-token-123' } });
    return { response, lines: response.ok ? (await response.text()).trimEnd().split('\n').map(line => JSON.parse(line)) : null };
  };
  const { response, lines } = await download(id);
  assert.equal(response.status, 200);
  assert.match(response.headers.get('content-type'), /^application\/jsonl/);
  assert.equal(lines[0].version, 3);
  assert.equal(lines[0].cwd, '.');
  assert.equal(lines.find(line => line.type === 'session_info').name, 'Notes ✓');
  assert.equal(lines.find(line => line.message?.role === 'system').message.content, 'You keep notes.');
  assert.deepEqual(lines.find(line => line.type === 'model_change'), { ...lines.find(line => line.type === 'model_change'), provider: 'fixture', modelId: 'scripted' });
  const messages = lines.filter(line => line.type === 'message').map(line => line.message);
  assert.ok(messages.some(m => m.role === 'user' && m.content.some?.(block => block.type === 'image' && block.data === PIXEL)));
  assert.ok(messages.some(m => m.role === 'assistant' && m.content.some(block => block.type === 'toolCall' && block.name === 'note')));
  assert.ok(messages.some(m => m.role === 'toolResult' && m.toolName === 'note'));
  assert.ok(messages.filter(m => m.role === 'assistant').every(m => m.usage));
  const compaction = lines.find(line => line.type === 'compaction');
  assert.equal(compaction.summary, 'SUMMARY: a note was saved.');
  assert.ok(lines.some(line => line.id === compaction.firstKeptEntryId));
  lines.slice(2).forEach((line, index) => assert.equal(line.parentId, lines[index + 1].id));
  assert.doesNotMatch(JSON.stringify(lines), new RegExp(cwd));

  const history = (await (await runtime.harness.conversation(id, ctx)).entries({ order: 'ascending' }, 100, undefined, ctx)).items;
  const branch = await runtime.fork(id, { ...scope, requestId: 'b-1', at: history.find(entry => entry.kind === 'pi.compaction').id });
  const branched = await download(branch.id, '');
  assert.equal(branched.lines[0].parentSession, undefined);
  assert.equal(branched.lines.some(line => line.type === 'session_info'), false);
  assert.deepEqual(branched.lines.filter(line => line.type === 'message' && line.message.role === 'user').map(line => line.message.content),
    lines.filter(line => line.type === 'message' && line.message.role === 'user').map(line => line.message.content));
  assert.ok(branched.lines.some(line => line.type === 'compaction'));

  assert.equal((await download(id, '', 'bob')).response.status, 404);
});

// ---- 14: the notes file ---------------------------------------------------------------------------

async function notesSetup(t, { notesFile = true, deps = {} } = {}) {
  const f = await setup(t, Array.from({ length: 8 }, (_, n) => message(`answer ${n}`)), { config: { execution: 'trusted-local-single-tenant' }, deps });
  const agentDefinition = definition({ instructions: 'You keep notes.', computer: { provider: 'local', notesFile } });
  const instructions = async () => JSON.stringify((await (await f.runtime.harness.conversation(f.id, ctx)).context(ctx)).messages.filter(m => m.role === 'system'));
  // The agent's own folder, <agent folder>/<conversation id>, holds its notes file.
  const home = join(f.cwd, String(f.id));
  await mkdir(home, { recursive: true });
  return { ...f, home, agentDefinition, instructions, say: (requestId, extra = {}) => f.run(requestId, requestId, { definition: agentDefinition, ...extra }) };
}

test('the notes file is read when a run starts, and an unchanged file does not reconfigure the conversation', async t => {
  const f = await notesSetup(t);
  await writeFile(join(f.home, 'AGENTS.md'), 'Maya likes window seats.\n');
  assert.equal((await f.say('one')).status, 'done');
  assert.match(await f.instructions(), /You keep notes\.\\n\\n# Notes file \(AGENTS\.md\)\\n\\nMaya likes window seats\./);
  assert.deepEqual((await f.runtime.snapshot(f.id, scope)).notesFile, { bytes: 25 });
  await eventually(() => f.frames.some(frame => !frame.busy && frame.notesFile?.bytes === 25));

  const configures = countConfigures(f.runtime);
  assert.equal((await f.say('two')).status, 'done');
  assert.equal(configures.count, 0);

  await writeFile(join(f.home, 'AGENTS.md'), 'Maya likes aisle seats now.\n');
  assert.equal((await f.say('three')).status, 'done');
  assert.equal(configures.count, 1, 'once for the definition; its tools are already in the order the conversation has them');
  assert.match(await f.instructions(), /aisle seats/);
  assert.deepEqual((await f.runtime.snapshot(f.id, scope)).notesFile, { bytes: 28 });
});

test('a notes file over 32 KB is not read and the agent is told; no file adds nothing; off means not read', async t => {
  const big = await notesSetup(t);
  await writeFile(join(big.home, 'AGENTS.md'), `secret-${'x'.repeat(40000)}`);
  assert.equal((await big.say('one')).status, 'done');
  const told = await big.instructions();
  assert.match(told, /# Notes file \(AGENTS\.md\)/);
  assert.match(told, /40 KB, over the 32 KB that is read, so it was not read/);
  assert.doesNotMatch(told, /secret-/);
  assert.deepEqual((await big.runtime.snapshot(big.id, scope)).notesFile, { bytes: 40007 });

  const none = await notesSetup(t);
  assert.equal((await none.say('one')).status, 'done');
  assert.doesNotMatch(await none.instructions(), /Notes file/);
  assert.equal((await none.runtime.snapshot(none.id, scope)).notesFile, null);

  const off = await notesSetup(t, { notesFile: false });
  await writeFile(join(off.home, 'AGENTS.md'), 'Never read.\n');
  assert.equal((await off.say('one')).status, 'done');
  assert.doesNotMatch(await off.instructions(), /Never read|Notes file/);
  assert.equal((await off.runtime.snapshot(off.id, scope)).notesFile, null);
});

test('a notes file that is a link is not followed', async t => {
  const f = await notesSetup(t);
  await writeFile(join(f.home, 'elsewhere.md'), 'Not the notes.\n');
  await symlink(join(f.home, 'elsewhere.md'), join(f.home, 'AGENTS.md'));
  assert.equal((await f.say('one')).status, 'done');
  assert.doesNotMatch(await f.instructions(), /Not the notes/);
});
