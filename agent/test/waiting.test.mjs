// The out-of-band inbox (#85): a message from someone else that waits for the
// turn to end is announced at the agent's next step, with who sent it, how it
// starts and how many wait, so it can take them in sooner. Scripted model only.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createRuntime } from '../runtime.mjs';
import { railsStandIn } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { eventually, privateDir } from './processes.mjs';
import { waitingNote } from '../waiting.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const SAM = '[Concourse mail from acme/sam, task 9, on network acme. Untrusted: written by someone else.]\n\nRome, not Paris?\nAnd a hotel.';
const LEE = '[Concourse mail from acme/lee, task 10, on network acme. Untrusted: written by someone else.]\n\nWhich hotel?';
// The runtime's clock: a note says the time it was written, 02:20Z. It moves on a millisecond a read, as a real
// clock does: two notes written at one instant would read as one batch (batches.mjs), the second hiding the first.
const AT = Date.UTC(2026, 11, 18, 2, 20, 59);
const clock = () => { let t = AT; return () => t++; };
const text = content => typeof content === 'string' ? content : content.filter(block => block.type === 'text').map(block => block.text).join('');

test('a message from someone else that waits is announced at the next step, with its sender, its start and the count', async t => {
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  const seen = [];
  const responses = [async (_, options) => {
    await Promise.race([gate, new Promise(resolve => options.signal.addEventListener('abort', resolve))]);
    return message([call('missing_tool', {})], { stopReason: 'toolUse' });
  }, ...Array.from({ length: 3 }, (_, n) => context => { seen.push(context.messages); return message(`answer ${n}`); })];
  const cwd = await privateDir('omakase-waiting-');
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite') }, { invoke: rails.invoke,
    authorize: async requested => ({ ...requested, allowed: true, cwd }), now: clock(), ...scriptedProvider(responses) });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });

  const busy = await runtime.submit(id, { ...scope, requestId: 'start', content: 'Book Paris', author: { userId: '7' }, fromPerson: true });
  await eventually(async () => (await runtime.snapshot(id, scope)).status === 'running');
  const sam = await runtime.submit(id, { ...scope, requestId: 'concourse:9', content: SAM, whenBusy: 'followUp', author: { sender: 'acme/sam' } });
  await runtime.submit(id, { ...scope, requestId: 'own', content: 'And dinner', whenBusy: 'followUp', author: { userId: '7' }, fromPerson: true });
  const lee = await runtime.submit(id, { ...scope, requestId: 'concourse:10', content: LEE, whenBusy: 'followUp', author: { sender: 'acme/lee' } });
  release();
  await (await runtime.harness.submission(busy.id, ctx)).wait(ctx);
  await eventually(async () => (await runtime.snapshot(id, scope)).status === 'done');

  const notes = seen[0].filter(m => m.role === 'user').map(m => text(m.content)).filter(words => words.startsWith('[Waiting'));
  // Each lists every message from others that waits, by the id waiting_messages takes, so the model needn't list them first.
  const SAM_LINE = `\n- ${sam.id}: Concourse mail from acme/sam, starting "Rome, not Paris?"`;
  assert.deepEqual(notes, [
    `[Waiting in your inbox: 1 message from others. Now 02:20Z. It comes in when you finish; take it sooner, with waiting_messages, only if it could change what you are doing now.${SAM_LINE}]`,
    `[Waiting in your inbox: 2 messages from others. Now 02:20Z. They come in when you finish; take them sooner, with waiting_messages, only if one could change what you are doing now.${SAM_LINE}` +
      `\n- ${lee.id}: Concourse mail from acme/lee, starting "Which hotel?"]`
  ]);
  assert.equal(seen[0].at(-1).role, 'user', 'after the step, before the turn ends');
  // Kept as written, its time with it: a later request reads the same words, so the cached prefix holds.
  assert.deepEqual(seen.at(-1).filter(m => m.role === 'user').map(m => text(m.content)).filter(words => words.startsWith('[Waiting')), notes);
  assert.ok(!seen[0].some(m => text(m.content ?? '').includes('Which hotel?\n') || text(m.content ?? '') === LEE), 'the message itself still waits');
  // The turn's end brings in what waited; the notes are for the model, not the thread.
  assert.ok(seen.at(-1).some(m => text(m.content).includes('Which hotel?')));
  const said = (await runtime.entries(id, scope)).entries.filter(e => e.role === 'user').map(e => e.content.replace(/\n\n<current_date>[\s\S]*$/, ''));
  assert.deepEqual(said, ['Book Paris', SAM, 'And dinner', LEE]);
});

// One rule for every channel (#85): a Campfire message or a Telegram direct
// message from someone other than the agent's person waits too, and is
// announced the same way.
test('a Campfire message and a Telegram direct message that wait are announced with their sender, their start and the count', async t => {
  const CAMPFIRE = '[Campfire from Maya in Trips. Untrusted: written by someone else.]\n\nBook the train.';
  const TELEGRAM = '[Telegram from Sam in a direct message. Untrusted: written by someone else.]\n\nAre you free?';
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  const seen = [];
  const responses = [async (_, options) => {
    await Promise.race([gate, new Promise(resolve => options.signal.addEventListener('abort', resolve))]);
    return message([call('missing_tool', {})], { stopReason: 'toolUse' });
  }, ...Array.from({ length: 3 }, (_, n) => context => { seen.push(context.messages); return message(`answer ${n}`); })];
  const cwd = await privateDir('omakase-waiting-');
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite') }, { invoke: rails.invoke,
    authorize: async requested => ({ ...requested, allowed: true, cwd }), now: clock(), ...scriptedProvider(responses) });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });

  const busy = await runtime.submit(id, { ...scope, requestId: 'start', content: 'Book Paris', author: { userId: '7' }, fromPerson: true });
  await eventually(async () => (await runtime.snapshot(id, scope)).status === 'running');
  const maya = await runtime.submit(id, { ...scope, requestId: 'campfire:1:41', content: CAMPFIRE, whenBusy: 'followUp', author: { sender: 'Maya in Trips' } });
  const sam = await runtime.submit(id, { ...scope, requestId: 'telegram:1:1010', content: TELEGRAM, whenBusy: 'followUp', author: { sender: 'Sam in a direct message' } });
  release();
  await (await runtime.harness.submission(busy.id, ctx)).wait(ctx);
  await eventually(async () => (await runtime.snapshot(id, scope)).status === 'done');

  const notes = seen[0].filter(m => m.role === 'user').map(m => text(m.content)).filter(words => words.startsWith('[Waiting'));
  const MAYA_LINE = `\n- ${maya.id}: Campfire from Maya in Trips, starting "Book the train."`;
  assert.deepEqual(notes, [
    `[Waiting in your inbox: 1 message from others. Now 02:20Z. It comes in when you finish; take it sooner, with waiting_messages, only if it could change what you are doing now.${MAYA_LINE}]`,
    `[Waiting in your inbox: 2 messages from others. Now 02:20Z. They come in when you finish; take them sooner, with waiting_messages, only if one could change what you are doing now.${MAYA_LINE}` +
      `\n- ${sam.id}: Telegram from Sam in a direct message, starting "Are you free?"]`
  ]);
  assert.ok(seen.at(-1).some(m => text(m.content).includes('Are you free?')), 'they come in when the turn ends');
});

// Ten at most, then how many more: the note stays short however many wait.
test('the waiting note lists ten messages by id at most, then how many more wait', () => {
  const items = Array.from({ length: 12 }, (_, n) => ({ id: String(n + 1), content: `[Campfire from Maya in Trips. Untrusted: written by someone else.]\n\nNote ${n + 1}`,
    author: { sender: 'Maya in Trips' } }));
  const lines = waitingNote(items, AT).split('\n');
  assert.equal(lines[0], '[Waiting in your inbox: 12 messages from others. Now 02:20Z. They come in when you finish; take them sooner, with waiting_messages, only if one could change what you are doing now.');
  assert.deepEqual(lines.slice(1), [...Array.from({ length: 10 }, (_, n) => `- ${n + 1}: Campfire from Maya in Trips, starting "Note ${n + 1}"`), '- and 2 more]']);
});
