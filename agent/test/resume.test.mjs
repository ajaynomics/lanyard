// An agent whose context is summarised mid-work, and whose first reply after
// the summary ends its turn, is told once to carry on (unanswered.mjs). Scripted
// models only.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createRuntime } from '../runtime.mjs';
import { RESUME } from '../unanswered.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall } from './scripted-provider.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { eventually, privateDir } from './processes.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const SUMMARY = '## Goal\nNote ten things.\n\n## Next Steps\n1. Note the rest, one at a time.\n\n## Critical Context\n- (none)';
const summarising = context => JSON.stringify(context.messages).includes('context summarization assistant');
const summarised = context => JSON.stringify(context.messages).includes('compacted into the following summary');
const textOf = m => typeof m.content === 'string' ? m.content : m.content.filter(b => b.type === 'text').map(b => b.text).join('');
// The summary the model reads says to carry on with work in progress.
const toldOnSummary = context => context.messages.some(m => m.role === 'user' &&
  textOf(m).includes('compacted into the following summary') && /carry on/i.test(textOf(m)));
const NOTES = 10;
// Blocking: the threshold is crossed before a request. Background: made beside
// the run, placed after a tool round. Overflow: the provider says the request was too long.
const KINDS = {
  blocking: { window: 4000, compaction: { reserveTokens: 1500, keepRecentTokens: 400, backgroundTokens: 0 } },
  background: { window: 6000, compaction: { reserveTokens: 1000, keepRecentTokens: 400, backgroundTokens: 3000 } },
  overflow: { window: 1000000, compaction: { reserveTokens: 1000, keepRecentTokens: 400, backgroundTokens: 0 }, overflowAt: 4 }
};

// A model that works through NOTES notes, one call each, but answers instead
// of carrying on the first `stops` times it sees a summary: what a real model
// may do when the newest words before it are a summary of its own work.
// `late`: it makes one more note after the summary first, unless the summary
// itself tells it to carry on. A question gets its answer.
async function setup(t, { window, compaction, overflowAt }, { stops = 1, late = false } = {}) {
  const cwd = await privateDir('omakase-resume-');
  const requests = [];
  let notes = 0, overflowed = false, stopped = 0, after = 0;
  const step = context => {
    if (summarising(context)) return message(SUMMARY);
    requests.push(context.messages);
    if (overflowAt === notes && !overflowed) {
      overflowed = true;
      return message('', { stopReason: 'error', errorMessage: 'prompt is too long: 999999 tokens > 200000 maximum' });
    }
    if (/two plus two/.test(textOf(context.messages.at(-1)))) return message('Four.');
    if (summarised(context) && stopped < stops && !(late && (toldOnSummary(context) || after++ === 0))) {
      stopped++;
      return message(`Where things stand: ${notes} noted. Next I will note the rest.`);
    }
    return notes < NOTES ? message([fauxToolCall('note', { key: `${notes++} `.repeat(300) })], { stopReason: 'toolUse' }) : message('All ten noted.');
  };
  const provider = scriptedProvider(Array(200).fill(step), { model: { contextWindow: window } });
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { maxRetries: 0, frameIntervalMs: 5 }, compaction }, {
    ...provider, authorize: async requested => ({ ...requested, allowed: true, cwd }), invoke: rails.invoke, frame: async () => {} });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const run = async (requestId, content) => {
    const submitted = await runtime.submit(id, { ...scope, requestId, content, definition: definition() });
    return (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  };
  const noted = () => rails.calls.filter(call => call.tool === 'note').length;
  return { runtime, id, run, requests, noted };
}

for (const [kind, options] of Object.entries(KINDS)) {
  test(`${kind}: a reply that ends the turn right after a mid-work summary is followed by a request that carries on`, async t => {
    const f = await setup(t, options);
    const outcome = await f.run('go', 'Note ten things, one at a time.');
    assert.equal(outcome.status, 'done');
    assert.equal(f.noted(), NOTES, `every note was made, not ${f.noted()} and an idle stop`);
    // The request after the early reply: the reply, then the note.
    const resumed = f.requests.findIndex(messages => messages.at(-1).role === 'user' && /carry on/i.test(textOf(messages.at(-1))));
    assert.ok(resumed > 0, 'a request told the agent to carry on');
    const [reply, note] = f.requests[resumed].slice(-2);
    assert.match(textOf(reply), /^Where things stand/);
    assert.equal(textOf(note), RESUME);
    const entries = (await f.runtime.entries(f.id, scope)).entries;
    // At most once a summary. A finished reply right after one is told too, and
    // says so again: here a background summary may land before the last answer.
    const told = f.requests.filter(messages => /carry on/i.test(textOf(messages.at(-1)))).length;
    assert.ok(told >= 1 && told <= entries.filter(entry => entry.role === 'summary').length, `told ${told} times`);
    // The person sees the early reply and the work after it, never the note.
    assert.ok(entries.some(entry => entry.role === 'assistant' && /^Where things stand/.test(entry.content)));
    assert.ok(!entries.some(entry => /carry on/i.test(entry.content)));
    assert.equal(entries.filter(entry => entry.role === 'user').length, 1);
  });
}

test('told once per summary: a second early reply after the note stands', async t => {
  const f = await setup(t, KINDS.overflow, { stops: 2 });
  const outcome = await f.run('go', 'Note ten things, one at a time.');
  assert.equal(outcome.status, 'done');
  assert.ok(f.noted() < NOTES);
  assert.equal(f.requests.filter(messages => /carry on/i.test(textOf(messages.at(-1)))).length, 1);
});

test('a summary the agent worked after, one made while idle, or one before its first reply to a message adds no note', async t => {
  const f = await setup(t, KINDS.blocking, { stops: 0 });
  assert.equal((await f.run('go', 'Note ten things, one at a time.')).status, 'done');
  assert.equal(f.noted(), NOTES);
  const summaries = async () => (await f.runtime.entries(f.id, scope)).entries.filter(entry => entry.role === 'summary').length;
  let before = await summaries();
  await f.runtime.compact(f.id, { ...scope, requestId: 'c-1' });
  await eventually(async () => (await summaries()) > before);
  before = await summaries();
  // Long messages: each run's first request is summarised before it is sent.
  for (let n = 0; n < 6; n++) assert.equal((await f.run(`more-${n}`, `${n} `.repeat(1000))).status, 'done');
  assert.ok((await summaries()) > before + 1, 'summarised before a reply to a message');
  assert.equal(f.requests.filter(messages => /carry on/i.test(textOf(messages.at(-1)))).length, 0);
});

// Seen live after #959: a model that makes another call or two after a summary,
// then stops with where things stand, was never told to carry on. Told with
// the summary itself, it goes on to the end.
for (const kind of ['blocking', 'overflow']) {
  test(`${kind}: a turn summarised mid-work carries on to its answer, past more calls after the summary`, async t => {
    const f = await setup(t, KINDS[kind], { late: true });
    const outcome = await f.run('go', 'Note ten things, one at a time.');
    assert.equal(outcome.status, 'done');
    assert.equal(f.noted(), NOTES, `every note was made, not ${f.noted()} and a stop`);
    const entries = (await f.runtime.entries(f.id, scope)).entries;
    assert.equal(entries.at(-1).role, 'assistant');
    assert.equal(entries.at(-1).content, 'All ten noted.');
    // The words are the model's alone: the thread never shows them.
    assert.ok(!entries.some(entry => /carry on/i.test(entry.content)));
  });
}

test('a message just after a summary gets its answer', async t => {
  const f = await setup(t, KINDS.blocking, { stops: 0 });
  assert.equal((await f.run('go', 'Note ten things, one at a time.')).status, 'done');
  const answer = async () => (await f.runtime.entries(f.id, scope)).entries.at(-1);
  // Made while idle, just before the message.
  const summaries = async () => (await f.runtime.entries(f.id, scope)).entries.filter(entry => entry.role === 'summary').length;
  const before = await summaries();
  await f.runtime.compact(f.id, { ...scope, requestId: 'c-1' });
  await eventually(async () => (await summaries()) > before);
  assert.equal((await f.run('q-1', 'What is two plus two?')).status, 'done');
  assert.deepEqual([(await answer()).role, (await answer()).content], ['assistant', 'Four.']);
  // Made before the first reply to a long message.
  assert.equal((await f.run('q-2', `${'1 '.repeat(500)}What is two plus two?`)).status, 'done');
  assert.deepEqual([(await answer()).role, (await answer()).content], ['assistant', 'Four.']);
  assert.ok(f.requests.at(-1).some(m => textOf(m).includes('compacted into the following summary')), 'the last request read a summary');
});
