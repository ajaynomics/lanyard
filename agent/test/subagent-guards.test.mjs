// subagent.mjs's guards that no test held: chooseModel's refusals, and how
// mirror() shows a helper's calls under its line, driven with a stand-in
// watch of the child's live doc and its entries.
import assert from 'node:assert/strict';
import test from 'node:test';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { chooseModel, mirror, subagentExtension, SUBAGENT_EXTENSION, HELPER_INSTRUCTIONS, RESEARCH_INSTRUCTIONS, RESEARCH_TOOLS } from '../subagent.mjs';
import { App, Definitions } from '../state.mjs';
import { BASH_TASKS_EXTENSION } from '../bash-tasks.mjs';

test('a helper asked for in a conversation with no agent yet, or by a name two models share, is refused in words', () => {
  assert.deepEqual(chooseModel(undefined, () => ({}), {}), { refusal: 'This conversation has no agent to lend a helper its model yet.' });
  const definition = { model: 'acme/own', helperModels: [
    { id: 'acme/swift-1', label: 'Swift (Acme)', name: 'Swift' }, { id: 'other/swift-1', label: 'Swift (Other)', name: 'Swift' }] };
  assert.deepEqual(chooseModel(definition, () => ({}), { model: 'swift' }),
    { refusal: '“swift” is more than one model here. Name one: Swift (Acme), Swift (Other).' });
});

test('a rerun of a helper call after a crash finds the child it made rather than making another', async () => {
  const tool = subagentExtension({ toolLine: slot => slot, modelOf: () => ({ reasoning: true }) }).tools[0];
  const made = [];
  const tx = { scanConversations: async () => ({ items: [{ id: 9 }] }), createConversation: async () => { made.push('child'); return { id: 10 }; },
    doc: async () => { throw new Error('read a document a rerun has no need of'); } };
  const stopHere = new Error('stop after the commit');
  const shown = [];
  const api = { callId: 'toolu_h', taskId: 7, conversationId: 3, agent: async () => ({ extensions: [] }), commit: async change => change(tx),
    details: async value => { shown.push(value); throw stopHere; } };
  await assert.rejects(tool.execute({ task: 'Job F.' }, api, ctx), stopHere);
  assert.deepEqual(made, []);
  assert.deepEqual(shown, [{ conversationId: 9, tools: [], count: 0 }]);
});

test("a helper's calls are all read back, past the first page of its entries", { timeout: 10_000 }, async () => {
  const tool = subagentExtension({ toolLine: slot => slot, modelOf: () => ({ reasoning: true }) }).tools[0];
  const entries = Array.from({ length: 70 }, (_, index) => ({ id: index + 1,
    model: [{ role: 'toolResult', toolCallId: `toolu_${index + 1}`, toolName: 'note', content: 'saved' }] }));
  const tx = { scanConversations: async () => ({ items: [{ id: 9 }] }),
    scanEntries: async ({ minEntryId }, limit) => {
      const items = entries.filter(entry => entry.id >= minEntryId).slice(0, limit);
      return { items, next: items.at(-1)?.id < entries.length ? 'more' : undefined };
    },
    entry: async () => ({ id: 71, model: [{ role: 'assistant', stopReason: 'stop', content: [{ type: 'text', text: 'All saved.' }] }] }) };
  const api = { callId: 'toolu_h', taskId: 7, conversationId: 3, agent: async () => ({ extensions: [] }), commit: async change => change(tx),
    details: async () => {}, snapshot: async () => ({}),
    watchDoc: async () => ({ value: undefined, start: () => {}, stop: async () => {} }),
    conversation: async () => ({ submit: async () => ({ wait: async () => ({ status: 'done', answer: 71 }) }) }) };
  const result = await tool.execute({ task: 'Save seventy notes.' }, api, ctx);
  assert.equal(result.details.count, 70);
  assert.equal(result.details.tools.at(-1).callId, 'toolu_70');
});

// A helper call's commit over stand-in documents, stopped once it shows its
// child: what the child's pi.agent and App scope were set to. The parent has
// whole results, its Rails tools (bot.) and helpers, and these tools.
async function madeChild(args, tools = ['read', 'bash', 'write', 'web_search', 'web_fetch', 'note']) {
  const docs = new Map();
  const at = (doc, id = 'session') => {
    const key = `${doc.definition?.kind ?? doc}:${id}`;
    if (!docs.has(key)) docs.set(key, doc.definition?.initial ? structuredClone(doc.definition.initial()) : {});
    return docs.get(key);
  };
  Object.assign(at(App, 3), { actorId: 'alice', workspaceId: 'one' });
  const stored = at(Definitions);
  stored.conversations[3] = 'd1';
  stored.byDigest.d1 = { instructions: 'You are Nia. Never visit example.test.', model: 'acme/own', thinkingLevel: 'medium' };
  const made = [];
  const tx = { scanConversations: async () => ({ items: [] }), createConversation: async () => { made.push(10); return { id: 10 }; },
    doc: async (doc, id) => at(doc, id) };
  const tool = subagentExtension({ toolLine: slot => slot, modelOf: () => ({ reasoning: true }) }).tools[0];
  const stopHere = new Error('stop after the commit');
  const api = { callId: 'toolu_h', taskId: 7, conversationId: 3, commit: async change => change(tx),
    agent: async () => ({ extensions: [{ name: 'omakase.whole-results' }, { name: 'bot.d1' }, { name: SUBAGENT_EXTENSION }, { name: BASH_TASKS_EXTENSION }],
      tools: tools.map(name => ({ name })) }),
    details: async () => { throw stopHere; } };
  let result;
  try { result = await tool.execute(args, api, ctx); } catch (error) { if (error !== stopHere) throw error; }
  return { result, made, agent: at('pi.agent', 10), scope: at(App, 10) };
}

test('a research helper gets only reading and search tools and a short brief, and keeps whole results and scope', async () => {
  const { agent, scope } = await madeChild({ task: 'Find X', mode: 'research' });
  assert.deepEqual(RESEARCH_TOOLS, ['read', 'grep', 'find', 'web_search', 'web_fetch']);
  assert.deepEqual(agent.tools, RESEARCH_TOOLS, 'an exact allowlist: the tools it lacks are simply not there');
  assert.equal(agent.instructions, RESEARCH_INSTRUCTIONS);
  assert.ok(RESEARCH_INSTRUCTIONS.startsWith(HELPER_INSTRUCTIONS), 'still a helper, reporting back');
  assert.deepEqual(agent.extensions, ['omakase.whole-results', 'bot.d1'], 'the same extensions as any helper');
  assert.deepEqual([scope.actorId, scope.workspaceId, scope.root], ['alice', 'one', { conversationId: 3, callId: 'toolu_h' }]);
});

test("a helper without a mode is made as before: every tool the agent has, and the agent's instructions", async () => {
  const { agent } = await madeChild({ task: 'Do X' });
  assert.equal(agent.tools, undefined, 'no allowlist');
  assert.equal(agent.instructions, `You are Nia. Never visit example.test.\n\n${HELPER_INSTRUCTIONS}`);
  assert.deepEqual(agent.extensions, ['omakase.whole-results', 'bot.d1'], 'no helpers, and no background commands (bash-tasks.mjs)');
});

test('a research helper for an agent with nothing to read or search with is refused in words, and no child is made', async () => {
  const { result, made } = await madeChild({ task: 'Find X', mode: 'research' }, ['bash', 'note']);
  assert.equal(result.isError, true);
  assert.match(result.output[0].text, /nothing to research with/);
  assert.deepEqual(made, []);
});

// mirror() over a child whose live doc is `value`, whose entries are `entries`,
// publishing each change; `deliver` sends it a watch call.
async function mirrored(t, value, { entries = [], pages } = {}) {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  let deliver;
  const watch = { value, start: callback => { deliver = callback; }, stop: async () => {} };
  const published = [];
  const stop = await mirror(pages ?? (async read => entries.filter(entry => entry.id > read)), { watchDoc: async () => watch }, ctx, 7,
    slot => ({ output: `running ${slot.callId}` }), async shown => { published.push(shown); }, 5);
  const flush = async () => {
    t.mock.timers.tick(5);
    for (let i = 0; i < 8; i++) await new Promise(resolve => setImmediate(resolve));
  };
  const send = async call => { deliver(call); await flush(); };
  return { published, stop, send, flush, last: () => published.at(-1)?.tools ?? [] };
}

const slot = (callId, status = 'running', extra = {}) => ({ callId, name: 'bash', status, ...extra });

test("a helper's call shows what it was given, and a done slot shows done, not its running line", async t => {
  const { send, last, stop } = await mirrored(t, {});
  await send({ kind: 'value', value: { tools: [slot('toolu_a', 'running', { arguments: { command: 'ls' } })] } });
  assert.deepEqual(last(), [{ callId: 'toolu_a', name: 'bash', status: 'running', output: 'running toolu_a', arguments: { command: 'ls' } }]);
  await send({ kind: 'value', value: { tools: [slot('toolu_a', 'done', { arguments: { command: 'ls' } })] } });
  assert.equal(last()[0].status, 'done');
  assert.equal(last()[0].output, 'running toolu_a', 'its running line is not read again once done');
  await stop();
});

test("a call whose result came back keeps it, though its slot still says running", async t => {
  const entries = [{ id: 1, model: [{ role: 'toolResult', toolCallId: 'toolu_b', toolName: 'bash', isError: true, content: 'exit 2' }] }];
  const { send, last, stop } = await mirrored(t, {}, { entries });
  await send({ kind: 'value', value: { tools: [slot('toolu_b')] } });
  assert.deepEqual(last(), [{ callId: 'toolu_b', name: 'bash', status: 'failed', output: 'exit 2' }]);
  await stop();
});

test('a call whose slot is gone is over, and anything still running when the mirror stops ends done', async t => {
  const { send, last, stop } = await mirrored(t, {});
  await send({ kind: 'value', value: { tools: [slot('toolu_c'), slot('toolu_d')] } });
  await send({ kind: 'value', value: { tools: [slot('toolu_d')] } });
  assert.deepEqual(last().map(each => [each.callId, each.status]), [['toolu_c', 'done'], ['toolu_d', 'running']]);
  const { tools } = await stop();
  assert.deepEqual(tools.map(each => [each.callId, each.status]), [['toolu_c', 'done'], ['toolu_d', 'done']]);
});

test('an unchanged line is published once, and a watch call that is not a value changes nothing', async t => {
  const { send, published, last, stop } = await mirrored(t, {});
  await send({ kind: 'value', value: { tools: [slot('toolu_e')] } });
  await send({ kind: 'value', value: { tools: [slot('toolu_e')] } });
  assert.equal(published.length, 1);
  await send({ kind: 'error', error: new Error('made-up watch error') });
  assert.equal(published.length, 1);
  assert.equal(last()[0].status, 'running');
  await stop();
});

test('nothing is published once the mirror stops, even a write that was waiting its turn', async t => {
  let release;
  const slow = new Promise(resolve => { release = resolve; });
  let reads = 0;
  const { send, flush, published, stop } = await mirrored(t, {}, { pages: async () => { if (reads++ === 0) await slow; return []; } });
  await send({ kind: 'value', value: { tools: [slot('toolu_f')] } });
  await send({ kind: 'value', value: { tools: [slot('toolu_f'), slot('toolu_g')] } });
  const stopped = stop();
  release();
  await flush();
  await stopped;
  assert.deepEqual(published.map(shown => shown.tools.map(each => each.callId)), [['toolu_f']]);
});
