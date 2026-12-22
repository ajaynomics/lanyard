// An Anthropic model is asked for a summary in the conversation's own request,
// with one message after it, so the summary reads the prompt cache the
// conversation wrote (agent/patches.mjs, earendil-works/pi#12644). A thread with
// no room left for that takes Durable's own summary request, decided by size
// before any request; a summary answered with a tool call fails, and is never
// asked again some other way. Other providers keep Durable's own summary
// request. Scripted models only.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { LiveDoc } from '@earendil-works/pi-durable';
import { createRuntime } from '../runtime.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { eventually, privateDir } from './processes.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
// Durable's summary prompt, which both of its requests carry.
const summarising = context => JSON.stringify(context.messages).includes('Create a structured context checkpoint summary');
const ANTHROPIC = 'anthropic-messages';
const COMPACTION = { keepRecentTokens: 1, reserveTokens: 1500, backgroundTokens: 0 };

// Every request the model gets, and its answer: `summary()` to a summary request, 'answer' to a turn.
function script(requests, summary) {
  return Array.from({ length: 40 }, () => (context, options) => {
    const asked = summarising(context);
    const { cacheRetention, sessionId, toolChoice, reasoning } = options ?? {};
    requests.push({ summary: asked, messages: structuredClone(context.messages), options: { cacheRetention, sessionId, toolChoice, reasoning } });
    return asked ? summary() : message('answer');
  });
}

async function setup(t, responses, { api, contextWindow = 100000, maxTokens = 500, compaction = COMPACTION } = {}) {
  const cwd = await privateDir('omakase-cached-compaction-');
  const provider = scriptedProvider(responses, { ...(api ? { api } : {}), model: { contextWindow, maxTokens } });
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { maxRetries: 0, frameIntervalMs: 5 }, compaction }, {
    ...provider, routes: [provider.model], authorize: async requested => ({ ...requested, allowed: true, cwd }),
    invoke: async () => ({ status: 'done', result: {} }), frame: async () => {} });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const run = async (requestId, content = requestId) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };
  const entries = async () => (await runtime.entries(id, scope)).entries;
  const failure = async () => (await runtime.harness.snapshot(LiveDoc, id, ctx))?.compactionFailure?.error;
  return { runtime, id, run, entries, failure, compact: () => runtime.compact(id, { ...scope, requestId: 'c-1' }) };
}

test('an Anthropic model is asked for the summary in the conversation\'s own request, cache kept, then the summary prompt', async t => {
  const requests = [];
  const f = await setup(t, script(requests, () => message('SUMMARY: two turns.')), { api: ANTHROPIC });
  for (const words of ['first', 'second']) assert.equal((await f.run(words)).status, 'done');
  await f.compact();
  await eventually(async () => (await f.entries()).some(entry => entry.role === 'summary'));

  const last = requests.filter(request => !request.summary).at(-1);
  const summaries = requests.filter(request => request.summary);
  assert.equal(summaries.length, 1);
  const [summary] = summaries;
  // The last turn's request is the summary request's start, unchanged: system prompt, tools and messages.
  assert.deepEqual(summary.messages.slice(0, last.messages.length), last.messages);
  assert.doesNotMatch(JSON.stringify(summary.messages), /context summarization assistant|<conversation>/);
  const prompt = summary.messages.at(-1);
  assert.equal(prompt.role, 'user');
  assert.match(JSON.stringify(prompt), /Create a structured context checkpoint summary/);
  assert.match(JSON.stringify(prompt), /call a tool/);
  // Cached as the conversation is, in its session, with the same tool choice and thinking.
  assert.equal(summary.options.cacheRetention, 'long');
  assert.equal(summary.options.sessionId, last.options.sessionId);
  assert.equal(summary.options.toolChoice, last.options.toolChoice);
  assert.equal(summary.options.reasoning, last.options.reasoning);
});

test('a summary request answered with a tool call fails, says so, and is not asked again', async t => {
  const requests = [];
  const f = await setup(t, script(requests, () => message([call('bash', { command: 'ls' })], { stopReason: 'toolUse' })), { api: ANTHROPIC });
  for (const words of ['first', 'second']) assert.equal((await f.run(words)).status, 'done');
  await f.compact();
  const error = await eventually(f.failure);
  assert.match(error, /called a tool instead of writing the summary/);
  assert.equal(requests.filter(request => request.summary).length, 1);
  assert.ok(!(await f.entries()).some(entry => entry.role === 'summary'));
});

// Blocking above 4000 of a 40000 window. The summary may take 0.8 of the 36000 reserved, capped at the model's own
// limit, so a 16000-token message leaves no room for 28800 but room for 1000, whatever the system prompt's size.
const TIGHT = { contextWindow: 40000, compaction: { keepRecentTokens: 1, reserveTokens: 36000, backgroundTokens: 0 } };
const big = 'filler '.repeat(9000);

test('a thread with no room left for the summary prompt and the summary is summarised by Durable\'s own request, and answered', async t => {
  const requests = [];
  const f = await setup(t, script(requests, () => message('SUMMARY: filler.')), { api: ANTHROPIC, ...TIGHT, maxTokens: 40000 });
  assert.equal((await f.run('first')).status, 'done');
  assert.equal((await f.run('second', big)).status, 'done');
  const summaries = requests.filter(request => request.summary);
  assert.equal(summaries.length, 1);
  assert.match(summaries[0].messages[0].content, /context summarization assistant/);
  assert.equal(summaries[0].options.cacheRetention, 'none');
  assert.ok((await f.entries()).some(entry => entry.role === 'summary'));
  assert.equal(await f.failure(), undefined);
});

test('a thread with room for them, past the same threshold, is summarised in its own request', async t => {
  const requests = [];
  const f = await setup(t, script(requests, () => message('SUMMARY: filler.')), { api: ANTHROPIC, ...TIGHT, maxTokens: 1000 });
  assert.equal((await f.run('first')).status, 'done');
  const first = requests.at(-1);
  assert.equal((await f.run('second', big)).status, 'done');
  const summaries = requests.filter(request => request.summary);
  assert.equal(summaries.length, 1);
  assert.deepEqual(summaries[0].messages.slice(0, first.messages.length), first.messages);
  assert.equal(summaries[0].options.cacheRetention, 'long');
});

test('another provider\'s model keeps Durable\'s own summary request: a summarizer\'s system prompt, the transcript as text, no cache', async t => {
  const requests = [];
  const f = await setup(t, script(requests, () => message('SUMMARY: two turns.')));
  for (const words of ['first', 'second']) assert.equal((await f.run(words)).status, 'done');
  await f.compact();
  await eventually(async () => (await f.entries()).some(entry => entry.role === 'summary'));
  const [summary] = requests.filter(request => request.summary);
  assert.deepEqual(summary.messages.map(message => message.role), ['system', 'user']);
  assert.match(summary.messages[0].content, /context summarization assistant/);
  assert.match(JSON.stringify(summary.messages[1]), /<conversation>/);
  assert.equal(summary.options.cacheRetention, 'none');
});
