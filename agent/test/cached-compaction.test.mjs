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
import { isDeepStrictEqual } from 'node:util';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { LiveDoc } from '@earendil-works/pi-durable';
import { createRuntime } from '../runtime.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { eventually, privateDir } from './processes.mjs';
import { definition } from './rails-stand-in.mjs';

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

async function setup(t, responses, { api, contextWindow = 100000, maxTokens = 500, compaction = COMPACTION, invoke = async () => ({ status: 'done', result: {} }) } = {}) {
  const cwd = await privateDir('omakase-cached-compaction-');
  const provider = scriptedProvider(responses, { ...(api ? { api } : {}), model: { contextWindow, maxTokens } });
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { maxRetries: 0, frameIntervalMs: 5 }, compaction }, {
    ...provider, routes: [provider.model], authorize: async requested => ({ ...requested, allowed: true, cwd }),
    invoke, frame: async () => {} });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const run = async (requestId, content = requestId, extra = {}) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content, ...extra });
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

// ---- a summary covers what it replaces, and nothing that is kept in full after it ----------------

// Since 18 Dec 2026 an Anthropic summary was written from the whole thread, though its newest messages
// stay after it: the model got its last stretch of work twice.
const RECENT = { keepRecentTokens: 1500, reserveTokens: 1500, backgroundTokens: 0 };
const marks = text => [...new Set(text.match(/\b(?:question|answer|result)-\d+\b/g) ?? [])];
const rolesOf = messages => messages.map(each => each.role);

// Turns of a question and a long answer, some through a tool, then what one summary reads and what the next turn does.
function working(requests, { tools = false } = {}) {
  let n = 0;
  return Array.from({ length: 80 }, () => context => {
    const asked = summarising(context);
    requests.push({ summary: asked, messages: structuredClone(context.messages) });
    if (asked) return message('SUMMARY: earlier work');
    if (tools && context.messages.at(-1).role !== 'toolResult') return message([call('note', { key: 'k' }, { id: `call-${++n}` })], { stopReason: 'toolUse' });
    return message(`answer-${tools ? n : ++n} `.repeat(300));
  });
}
// Every mark of the thread before the summary is in what it reads or kept after it, and none is in both.
function assertSplit(requests, all, label) {
  const at = requests.findLastIndex(request => request.summary), [asked, next] = [requests[at], requests[at + 1]];
  const covered = marks(JSON.stringify(asked.messages)), kept = marks(JSON.stringify(next.messages)).filter(mark => all.includes(mark));
  assert.ok(kept.length > 0 && covered.length > 0, `${label}: some of each`);
  assert.deepEqual(covered.filter(mark => kept.includes(mark)), [], `${label}: nothing twice`);
  assert.deepEqual([...covered, ...kept].sort(), [...all].sort(), `${label}: nothing lost`);
  return { asked, next, covered, kept };
}

test('a summary is written from the messages it replaces, not those kept in full after it; nothing is lost, and the next summary does the same', async t => {
  for (const api of [ANTHROPIC, undefined]) {
    const requests = [], label = api ?? 'another provider';
    const f = await setup(t, working(requests), { api, compaction: RECENT });
    for (let n = 1; n <= 6; n++) assert.equal((await f.run(`question-${n}`)).status, 'done');
    await f.compact();
    await eventually(async () => (await f.entries()).some(entry => entry.role === 'summary'));
    await f.run('question-7');
    const first = assertSplit(requests, [1, 2, 3, 4, 5, 6].flatMap(n => [`question-${n}`, `answer-${n}`]), label);

    // The second reads the first summary and what was kept beside it, then the newer messages it replaces.
    for (let n = 8; n <= 11; n++) await f.run(`question-${n}`);
    await f.runtime.compact(f.id, { ...scope, requestId: 'c-2' });
    await eventually(async () => (await f.entries()).filter(entry => entry.role === 'summary').length === 2);
    await f.run('question-12');
    const since = [...first.kept, ...[7, 8, 9, 10, 11].flatMap(n => [`question-${n}`, `answer-${n}`])];
    const second = assertSplit(requests, since, `${label}, second`);
    assert.match(JSON.stringify(second.asked.messages), /SUMMARY: earlier work/);
  }
});

test('a Claude summary request is the start of one the conversation sent, so it still reads its cache, then the prompt', async t => {
  const requests = [];
  const f = await setup(t, working(requests), { api: ANTHROPIC, compaction: RECENT });
  for (let n = 1; n <= 6; n++) await f.run(`question-${n}`);
  await f.compact();
  await eventually(async () => (await f.entries()).some(entry => entry.role === 'summary'));
  const read = requests.find(request => request.summary).messages.slice(0, -1);
  assert.equal(read[0].role, 'system');
  assert.ok(requests.some(request => !request.summary && request.messages.length === read.length && isDeepStrictEqual(request.messages, read)),
    'exactly what a turn sent, which wrote the cache');
});

test('a cut inside one long turn never parts a tool call from its result: each pair is in the summary or kept whole', async t => {
  const requests = [];
  let n = 0;
  const step = context => {
    const asked = summarising(context);
    requests.push({ summary: asked, messages: structuredClone(context.messages) });
    if (asked) return message('SUMMARY: earlier work');
    // Eleven rounds of a call and its result for one question; a second question only ends the thread.
    return n < 11 ? message([call('note', { key: `answer-${++n}` }, { id: `call-${n}` })], { stopReason: 'toolUse' }) : message('done');
  };
  let made = 0;
  const f = await setup(t, Array(40).fill(step), { api: ANTHROPIC, compaction: RECENT, invoke: async () => ({ status: 'done', result: `result-${++made} `.repeat(90) }) });
  const say = requestId => f.run(requestId, requestId, { definition: definition({ capabilities: [] }) });
  await say('question-1');
  await f.compact();
  await eventually(async () => (await f.entries()).some(entry => entry.role === 'summary'));
  await say('question-2');
  const rounds = Array.from({ length: 11 }, (_, index) => index + 1);
  const { covered, kept } = assertSplit(requests, ['question-1', ...rounds.flatMap(k => [`answer-${k}`, `result-${k}`])], 'one turn');
  for (const side of [covered, kept]) assert.deepEqual(side.filter(mark => mark.startsWith('answer')).map(mark => mark.slice(7)), side.filter(mark => mark.startsWith('result')).map(mark => mark.slice(7)));
  assert.ok(covered.includes('answer-1') && kept.includes('answer-11'), 'the cut is inside the turn');
});

test('a summary begun while a tool runs reads no result without its call', async t => {
  const requests = [], held = Promise.withResolvers(), started = Promise.withResolvers();
  let calls = 0;
  const f = await setup(t, working(requests, { tools: true }), { api: ANTHROPIC, compaction: RECENT,
    invoke: async () => { if (++calls === 6) { started.resolve(); await held.promise; } return { status: 'done', result: `result-${calls} `.repeat(60) }; } });
  const say = requestId => f.run(requestId, requestId, { definition: definition({ capabilities: [] }) });
  for (let n = 1; n <= 5; n++) assert.equal((await say(`question-${n}`)).status, 'done');
  t.after(() => held.resolve());
  const sixth = say('question-6');
  await started.promise;
  await f.compact();
  await eventually(async () => requests.some(request => request.summary));
  held.resolve();
  assert.equal((await sixth).status, 'done');
  const { messages } = requests.find(request => request.summary);
  const made = messages.flatMap(each => each.role === 'assistant' ? each.content.filter(block => block.type === 'toolCall').map(block => block.id) : []);
  assert.deepEqual(messages.filter(each => each.role === 'toolResult').map(each => each.toolCallId), made, `${rolesOf(messages)}`);
  assert.doesNotMatch(JSON.stringify(messages), /question-6|history ends before this call completed/);
});
