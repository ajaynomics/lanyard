// The sidecar's built-in capabilities: helpers and web
// search. Scripted model, a Rails stand-in and stubbed provider responses
// (recorded shapes) only: no request leaves the process.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { getCurrentTools } from '@earendil-works/pi-ai/utils/transcript';
import { createRuntime } from '../runtime.mjs';
import { UsageDoc } from '@earendil-works/pi-durable';
import { App } from '../state.mjs';
import { HELPER_INSTRUCTIONS, mirror } from '../subagent.mjs';
import { toolLine } from '../runtime.mjs';
import { SEARCH_MODEL, searchCodex, searchGoogleAiUltra, answerWithSources } from '../web-search.mjs';
import { CLAUDE_CODE_VERSION } from '../claude-subscription.mjs';
import { nonLocalAttempts } from './local-only.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const toolUse = (name, args, id) => message(call(name, args, { id }), { stopReason: 'toolUse' });
// `deps.answer(requested, allowed)`: Rails' answer, given the fixture's own.
async function fixture(t, responses, { deps: { answer = (_requested, allowed) => allowed, ...deps } = {}, ...config } = {}) {
  const cwd = await privateDir('omakase-capabilities-');
  const provider = deps.models ? {} : scriptedProvider(responses);
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), ...config }, { ...provider,
    authorize: async requested => answer(requested, { ...requested, allowed: requested.actorId === 'alice' && requested.workspaceId === 'one', cwd }),
    invoke: rails.invoke, ...deps });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  return { runtime, id, rails, provider, cwd };
}
const wait = async (runtime, sub) => (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
const until = (fn, ms = 5000, what = 'condition did not hold') => waitFor(fn, ms, what, 10);

test('a helper runs the task in a child conversation and its answer is the call result; its calls reach Rails as the root', async t => {
  const frames = [], seen = {};
  const f = await fixture(t, [
    toolUse('subagent', { task: 'Save the note, then ask.' }, 'toolu_h'),
    context => {
      seen.instructions = JSON.stringify(context);
      seen.tools = getCurrentTools(context.messages).map(tool => tool.name);
      seen.task = JSON.stringify(context.messages);
      return toolUse('note', { key: 'k' }, 'toolu_n');
    },
    toolUse('ask', { question: 'Tea?' }, 'toolu_a'),
    message('The helper saved it; the person wants tea.'),
    message('All done.')
  ], { limits: { frameIntervalMs: 20 }, deps: { frame: async data => { frames.push(data); } } });
  const sub = await f.runtime.submit(f.id, { ...scope, requestId: 'help', content: 'get help', definition: definition({ instructions: 'Fixture persona.' }) });

  // The child's question waits like any call, under the root; the root's doorbell finds it.
  await until(async () => f.rails.keys().length === 1);
  assert.equal((await f.runtime.snapshot(f.id, scope)).status, 'waiting');
  // Long enough for the helper's running call to reach a frame.
  await until(async () => frames.some(frame => frame.tools.some(tool => tool.callId === 'toolu_h/toolu_a')));
  const key = f.rails.keys()[0];
  f.rails.decide(key, { selections: ['Tea'] });
  assert.deepEqual(await f.runtime.wake(f.id, { ...scope, key }), { rung: true });
  assert.equal((await wait(f.runtime, sub)).status, 'done');

  assert.deepEqual(f.rails.calls.map(c => [c.tool, c.conversationId, c.callId]),
    [['note', String(f.id), 'toolu_h/toolu_n'], ['ask', String(f.id), 'toolu_h/toolu_a'], ['ask', String(f.id), 'toolu_h/toolu_a']]);
  // The parent's model, instructions and tools, without helpers of its own.
  assert.match(seen.instructions, /Fixture persona\./);
  assert.ok(seen.instructions.includes(HELPER_INSTRUCTIONS));
  assert.ok(seen.tools.includes('note') && seen.tools.includes('codemode'));
  assert.equal(seen.tools.includes('subagent'), false);
  assert.match(seen.task, /Save the note, then ask\./);

  const { entries } = await f.runtime.entries(f.id, scope);
  const result = entries.find(e => e.role === 'toolResult');
  assert.equal(result.toolName, 'subagent');
  assert.equal(result.content, 'The helper saved it; the person wants tea.');
  assert.equal(entries.at(-1).content, 'All done.');
  // The root's run bound counts the helper's model requests too.
  assert.equal((await f.runtime.harness.snapshot(App, f.id, ctx)).bounds.requests, 5);
  // The helper's running calls show under its line in the root's frames.
  await until(async () => frames.at(-1)?.busy === false);
  const helperTools = frames.flatMap(frame => frame.tools).filter(tool => tool.callId.startsWith('toolu_h/'));
  assert.ok(helperTools.some(tool => tool.callId === 'toolu_h/toolu_a' && tool.name === 'ask'), JSON.stringify(helperTools));
  assert.ok(frames.flatMap(frame => frame.tools).some(tool => tool.callId === 'toolu_h' && tool.name === 'subagent'));
  // A running call's line says what it was given; the helper's own, how many calls it has made.
  assert.ok(helperTools.some(tool => tool.callId === 'toolu_h/toolu_a' && tool.arguments?.question === 'Tea?'), JSON.stringify(helperTools));
  assert.ok(frames.flatMap(frame => frame.tools).some(tool => tool.callId === 'toolu_h' && tool.count === 2));
  // Its result keeps every call, settled, with what went in and what came back.
  assert.deepEqual(result.calls.map(c => [c.callId, c.name, c.status, c.arguments]),
    [['toolu_n', 'note', 'done', { key: 'k' }], ['toolu_a', 'ask', 'done', { question: 'Tea?' }]]);
  assert.match(result.calls[1].output, /Tea/);
  assert.equal(result.callCount, 2);
});

test('a helper call that failed is kept as failed, and none is left running', async t => {
  const f = await fixture(t, [toolUse('subagent', { task: 'Try it.' }, 'toolu_h'), toolUse('no_such_tool', { x: 1 }, 'toolu_x'),
    message('It failed.'), message('Done.')]);
  await wait(f.runtime, await f.runtime.submit(f.id, { ...scope, requestId: 'fail', content: 'x', definition: definition() }));
  const { entries } = await f.runtime.entries(f.id, scope);
  const result = entries.find(e => e.role === 'toolResult' && e.toolName === 'subagent');
  assert.deepEqual(result.calls.map(c => [c.callId, c.name, c.status]), [['toolu_x', 'no_such_tool', 'failed']]);
  assert.ok(result.calls[0].output.length > 0);
});

test('the helper runs within the parent run\'s request bound', async t => {
  const f = await fixture(t, [toolUse('subagent', { task: 'Loop.' }, 'toolu_h'), toolUse('note', { key: 'a' }, 'n1'),
    toolUse('note', { key: 'b' }, 'n2'), message('never')], { limits: { maxRequests: 3, maxRetries: 0 } });
  await wait(f.runtime, await f.runtime.submit(f.id, { ...scope, requestId: 'bound', content: 'x', definition: definition() }));
  const { entries } = await f.runtime.entries(f.id, scope);
  const result = entries.find(e => e.role === 'toolResult' && e.toolName === 'subagent');
  assert.equal(result.isError, true);
  assert.match(result.content, /stopped without an answer/);
  assert.equal(f.rails.calls.length, 2);
});

test('an agent without helpers has no subagent tool', async t => {
  const f = await fixture(t, [message('one')]);
  await wait(f.runtime, await f.runtime.submit(f.id, { ...scope, requestId: 'x', content: 'x', definition: definition({ capabilities: ['codemode'] }) }));
  const tools = (await (await f.runtime.harness.conversation(f.id, ctx)).agent(ctx)).tools.map(tool => tool.name);
  assert.equal(tools.includes('subagent'), false);
});

// A helper only thinking or writing, with no call of its own, changes nothing
// its line shows; the parent's frames must still go on, or Rails takes the
// parent for stuck (Conversation::QUIET_LIMIT). While its run is busy its line
// beats every helperBeatMs (a minute), so the parent's frames keep coming.
test('a helper that only thinks, with no call of its own, still keeps the parent\'s frames coming', async t => {
  const frames = [];
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  const f = await fixture(t, [
    toolUse('subagent', { task: 'Think it over.' }, 'toolu_h'),
    async () => { await gate; return message('Thought it over.'); },
    message('All done.')
  ], { limits: { frameIntervalMs: 20, helperBeatMs: 50 }, deps: { frame: async data => { frames.push(data); } } });
  t.after(() => release());
  const sub = await f.runtime.submit(f.id, { ...scope, requestId: 'help', content: 'get help', definition: definition({}) });

  const helperFrames = () => frames.filter(frame => frame.busy && frame.tools.some(tool => tool.callId === 'toolu_h'));
  try {
    await until(async () => helperFrames().length > 0);
    const before = helperFrames().length;
    // The helper is held mid-request: nothing it shows changes, yet frames go on.
    await until(async () => helperFrames().length >= before + 3, 3000);
  } finally { release(); }
  assert.equal((await wait(f.runtime, sub)).status, 'done');
});

// Only a child whose model is generating beats: that is the work its line
// can't show. In a tool round it has a run but no generation (live.d.ts,
// LiveState), and a wait on a person is such a round. A beat then would reset
// the parent's quiet clock for ever once the parent reads running again (its
// request past expiresAt, runtime.mjs). With no run, as for the moment between
// its run's end and its call's, no beat either. Driven through mirror() with a
// stand-in watch of the child's live doc.
test('a helper\'s line beats only while its model generates: in a tool round, a wait on a person among them, or with no run, no beat', async t => {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  const flush = async ms => {
    t.mock.timers.tick(ms);
    for (let i = 0; i < 6; i++) await new Promise(resolve => setImmediate(resolve));
  };
  let deliver;
  const watch = { value: { run: {}, generation: { attempt: 1 } }, start: callback => { deliver = callback; }, stop: async () => {} };
  const published = [];
  const stop = await mirror(async () => [], { watchDoc: async () => watch }, ctx, 7, toolLine, async value => { published.push(value); }, 5, 10);
  t.after(() => stop());
  const beats = () => published.filter(value => value.beat).length;
  await flush(10);
  await flush(10);
  assert.ok(beats() >= 2, `expected at least 2 beats while generating, got ${beats()}`);

  for (const [state, why] of [[{ run: {}, tools: [{ callId: 'toolu_a', name: 'ask', status: 'running' }] }, 'no beat while it waits on a person'],
    [{}, 'no beat while the child has no run']]) {
    deliver({ kind: 'value', value: state });
    // Drain any beat already scheduled before the state changed, then advance 15 beat intervals.
    await flush(30);
    const from = beats();
    await flush(150);
    assert.equal(beats(), from, why);
  }
});

// The same through the whole sidecar: a helper waits on the person's answer,
// and while it waits the parent's frames stop, beats and all.
test('a helper waiting on the person sends the parent no more frames while it waits', async t => {
  const BEAT_MS = 50_002, FRAME_MS = 50_001;
  const beats = [], frameTimers = new Set();
  const realSetInterval = globalThis.setInterval, realClearInterval = globalThis.clearInterval;
  const realSetTimeout = globalThis.setTimeout, realClearTimeout = globalThis.clearTimeout;
  t.mock.method(globalThis, 'setInterval', (fn, ms, ...args) => {
    if (ms !== BEAT_MS) return realSetInterval(fn, ms, ...args);
    const entry = { fn, active: true };
    beats.push(entry);
    return entry;
  });
  t.mock.method(globalThis, 'clearInterval', handle => {
    if (handle && typeof handle === 'object' && 'active' in handle) { handle.active = false; return; }
    return realClearInterval(handle);
  });
  t.mock.method(globalThis, 'setTimeout', (fn, ms, ...args) => {
    if (ms !== FRAME_MS) return realSetTimeout(fn, ms, ...args);
    const entry = { fn };
    frameTimers.add(entry);
    return entry;
  });
  t.mock.method(globalThis, 'clearTimeout', handle => {
    if (frameTimers.delete(handle)) return;
    return realClearTimeout(handle);
  });
  const flushFrames = async () => {
    for (let i = 0; i < 6; i++) {
      for (const entry of [...frameTimers]) { frameTimers.delete(entry); entry.fn(); }
      await new Promise(resolve => setImmediate(resolve));
    }
  };
  const frames = [];
  const f = await fixture(t, [
    toolUse('subagent', { task: 'Ask the person.' }, 'toolu_h'),
    toolUse('ask', { question: 'Tea?' }, 'toolu_a'),
    message('Tea it is.'),
    message('All done.')
  ], { limits: { frameIntervalMs: FRAME_MS, helperBeatMs: BEAT_MS }, deps: { frame: async data => { frames.push(data); } } });
  const sub = await f.runtime.submit(f.id, { ...scope, requestId: 'help', content: 'get help', definition: definition({}) });

  await until(async () => f.rails.keys().length === 1);
  await until(async () => { await flushFrames(); return frames.some(frame => frame.tools.some(tool => tool.callId === 'toolu_h/toolu_a')); });
  // Its question is on the parent's line; flush any pending frame, then drive 8 beat ticks while it waits.
  await flushFrames();
  const waiting = frames.length;
  assert.ok(beats.some(entry => entry.active), 'helper beat timer is registered');
  for (let i = 0; i < 8; i++) {
    for (const entry of beats) if (entry.active) entry.fn();
    await flushFrames();
  }
  assert.equal(frames.length, waiting, 'no frame while the helper waits on the person (8 beats\' time)');

  const key = f.rails.keys()[0];
  f.rails.decide(key, { selections: ['Tea'] });
  assert.deepEqual(await f.runtime.wake(f.id, { ...scope, key }), { rung: true });
  assert.equal((await wait(f.runtime, sub)).status, 'done');
});

test('one script starts two helpers at once; both answer, and each one\'s calls show under its own line', async t => {
  const frames = [];
  const script = [
    "const [a, b] = await Promise.all([tools.subagent({ task: 'Job A.' }), tools.subagent({ task: 'Job B.' })]);",
    "return [a, b].join(' | ');"
  ].join('\n');
  // Each helper asks the person; both questions wait at once, so the helpers run side by side, not in turn.
  const queues = {
    parent: [toolUse('codemode', { code: script }, 'toolu_s'), message('Both answered.')],
    'Job A.': [toolUse('ask', { question: 'Tea?' }, 'toolu_a'), message('A is done.')],
    'Job B.': [toolUse('ask', { question: 'Cake?' }, 'toolu_b'), message('B is done.')]
  };
  const answer = context => {
    const text = JSON.stringify(context);
    const key = text.includes(HELPER_INSTRUCTIONS) ? ['Job A.', 'Job B.'].find(each => text.includes(each)) : 'parent';
    return queues[key].shift();
  };
  const f = await fixture(t, Array.from({ length: 6 }, () => answer),
    { limits: { frameIntervalMs: 20 }, deps: { frame: async data => { frames.push(data); } } });
  const sub = await f.runtime.submit(f.id, { ...scope, requestId: 'fan', content: 'two jobs', definition: definition() });

  await until(async () => f.rails.keys().length === 2);
  // Each helper is a call of the script's; its own calls reach Rails, and show, under it.
  assert.deepEqual(f.rails.calls.map(c => [c.arguments.question, c.callId]).sort(),
    [['Cake?', 'toolu_s/c2/toolu_b'], ['Tea?', 'toolu_s/c1/toolu_a']]);
  const shown = () => frames.flatMap(frame => frame.tools);
  for (const [line, call] of [['toolu_s/c1', 'toolu_s/c1/toolu_a'], ['toolu_s/c2', 'toolu_s/c2/toolu_b']]) {
    await until(async () => shown().some(tool => tool.callId === call && tool.name === 'ask'));
    assert.ok(shown().some(tool => tool.callId === line && tool.name === 'subagent'), JSON.stringify(shown()));
  }
  for (const key of f.rails.keys()) {
    f.rails.decide(key, { selections: ['Yes'] });
    await f.runtime.wake(f.id, { ...scope, key });
  }
  assert.equal((await wait(f.runtime, sub)).status, 'done');

  const { entries } = await f.runtime.entries(f.id, scope);
  const result = entries.find(e => e.role === 'toolResult');
  assert.equal(result.toolName, 'codemode');
  assert.match(result.content, /A is done\. \| B is done\./);
  assert.equal(entries.at(-1).content, 'Both answered.');
});

// ---- web search ---------------------------------------------------------------------------------

const sse = events => new Response(events.map(event => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(''),
  { status: 200, headers: { 'content-type': 'text/event-stream' } });
const RAILS_POST = 'https://rubyonrails.org/2026/11/rails-8-2';
// What Anthropic streams for one search, as recorded from the Messages API (contents shortened).
const anthropicSearch = () => sse([
  { type: 'message_start', message: { id: 'msg_1', type: 'message', role: 'assistant', model: SEARCH_MODEL, content: [],
    usage: { input_tokens: 1200, cache_creation_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 3 } } },
  { type: 'content_block_start', index: 0, content_block: { type: 'server_tool_use', id: 'srvtoolu_1', name: 'web_search', input: {} } },
  { type: 'content_block_delta', index: 0, delta: { type: 'input_json_delta', partial_json: '{"query":"rails 8.2"}' } },
  { type: 'content_block_stop', index: 0 },
  { type: 'content_block_start', index: 1, content_block: { type: 'web_search_tool_result', tool_use_id: 'srvtoolu_1', content: [
    { type: 'web_search_result', title: 'Rails 8.2 released', url: RAILS_POST, encrypted_content: 'opaque', page_age: null },
    { type: 'web_search_result', title: 'Other', url: 'https://example.com/other', encrypted_content: 'opaque', page_age: null }] } },
  { type: 'content_block_stop', index: 1 },
  { type: 'content_block_start', index: 2, content_block: { type: 'text', text: '', citations: [] } },
  { type: 'content_block_delta', index: 2, delta: { type: 'citations_delta', citation: { type: 'web_search_result_location',
    cited_text: 'Rails 8.2 is out', url: RAILS_POST, title: 'Rails 8.2 released', encrypted_index: 'opaque' } } },
  { type: 'content_block_delta', index: 2, delta: { type: 'text_delta', text: 'Rails 8.2 is out.' } },
  { type: 'content_block_stop', index: 2 },
  { type: 'message_delta', delta: { stop_reason: 'end_turn', stop_sequence: null }, usage: { output_tokens: 40, server_tool_use: { web_search_requests: 1 } } },
  { type: 'message_stop' }]);

test('web search on a Claude subscription asks Anthropic as Claude Code and answers with linked sources', async t => {
  const requests = [];
  const token = 'sk-ant-oat01-synthetic-not-a-token';
  const provider = scriptedProvider([toolUse('web_search', { query: 'rails 8.2' }, 'toolu_w'), message('Rails 8.2 is out.')], { provider: 'anthropic' });
  const f = await fixture(t, [], { deps: { ...provider, model: { provider: 'anthropic', modelId: 'scripted' },
    credential: async id => id === 'anthropic' ? { type: 'api_key', key: token } : undefined,
    fetch: async (url, init) => { requests.push({ url, init }); return anthropicSearch(); } } });
  const before = nonLocalAttempts();
  await wait(f.runtime, await f.runtime.submit(f.id, { ...scope, requestId: 'search', content: 'what is new', definition: definition({ model: 'anthropic/scripted' }) }));

  assert.equal(requests.length, 1);
  const [{ url, init }] = requests;
  assert.equal(url, 'https://api.anthropic.com/v1/messages');
  assert.equal(init.headers.authorization, `Bearer ${token}`);
  assert.equal(init.headers['anthropic-beta'], 'claude-code-20250219,oauth-2025-04-20');
  assert.equal(init.headers['user-agent'], `claude-cli/${CLAUDE_CODE_VERSION}`);
  assert.equal(init.headers['x-app'], 'cli');
  const body = JSON.parse(init.body);
  assert.equal(body.model, 'claude-haiku-5-5');
  assert.deepEqual(body.tools, [{ type: 'web_search_20250305', name: 'web_search', max_uses: 5 }]);
  assert.match(body.system[0].text, /^x-anthropic-billing-header:/);
  assert.equal(body.system[1].text, "You are Claude Code, Anthropic's official CLI for Claude.");
  assert.match(body.messages[0].content, /rails 8\.2/);

  const { entries } = await f.runtime.entries(f.id, scope);
  const result = entries.find(e => e.role === 'toolResult');
  assert.equal(result.toolName, 'web_search');
  assert.equal(result.content, `Rails 8.2 is out.\n\nSources:\n- [Rails 8.2 released](${RAILS_POST})`);
  // The search is a request of the run, and its spend is in the conversation's totals.
  assert.equal((await f.runtime.harness.snapshot(App, f.id, ctx)).bounds.requests, 3);
  const usage = await f.runtime.harness.snapshot(UsageDoc, f.id, ctx);
  assert.equal(usage.tools.web_search.input, 1200);
  assert.equal(usage.tools.web_search.output, 40);
  assert.ok(usage.tools.web_search.cost.total > 0);
  assert.equal(nonLocalAttempts(), before);
});

test('a web search says it is not the AI gateway, so a client workspace\'s is refused and never sent', async t => {
  const requests = [], asked = [];
  const provider = scriptedProvider([toolUse('web_search', { query: 'rails 8.2' }, 'toolu_w'), message('No search.')], { provider: 'anthropic' });
  const f = await fixture(t, [], { deps: { ...provider, model: { provider: 'anthropic', modelId: 'scripted' },
    credential: async id => id === 'anthropic' ? { type: 'api_key', key: 'sk-ant-oat01-synthetic-not-a-token' } : undefined,
    // As Rails answers a client workspace that let this model through (AiGateway): searches are refused.
    answer: (requested, allowed) => { asked.push(requested); return requested.gateway === false && asked.filter(r => 'gateway' in r).length > 1
      ? { allowed: false, refused: 'gateway_only' } : allowed; },
    fetch: async (url, init) => { requests.push({ url, init }); return anthropicSearch(); } } });
  await wait(f.runtime, await f.runtime.submit(f.id, { ...scope, requestId: 'search', content: 'what is new', definition: definition({ model: 'anthropic/scripted' }) }));

  assert.equal(requests.length, 0, 'nothing reached the search');
  assert.ok(asked.filter(requested => requested.gateway === false).length >= 2, 'the search asked, saying it is not the gateway');
  const result = (await f.runtime.entries(f.id, scope)).entries.find(e => e.role === 'toolResult' && e.toolName === 'web_search');
  assert.match(result.content, /not allowed now/);
});

test('web search on the pasted Anthropic API key asks the same search as plain API traffic: x-api-key, no Claude Code', async t => {
  const requests = [];
  const key = 'sk-ant-usr01-made-up-for-tests-only-wxyz';
  const provider = scriptedProvider([toolUse('web_search', { query: 'rails 8.2' }, 'toolu_w'), message('Rails 8.2 is out.')], { provider: 'anthropic-api' });
  const f = await fixture(t, [], { deps: { ...provider, model: { provider: 'anthropic-api', modelId: 'scripted' },
    credential: async id => id === 'anthropic-api' ? { type: 'api_key', key } : undefined,
    fetch: async (url, init) => { requests.push({ url, init }); return anthropicSearch(); } } });
  await wait(f.runtime, await f.runtime.submit(f.id, { ...scope, requestId: 'search', content: 'what is new', definition: definition({ model: 'anthropic-api/scripted' }) }));

  const [{ url, init }] = requests;
  assert.equal(url, 'https://api.anthropic.com/v1/messages');
  assert.equal(init.headers['x-api-key'], key);
  for (const header of ['authorization', 'anthropic-beta', 'user-agent', 'x-app']) assert.equal(init.headers[header], undefined, header);
  const body = JSON.parse(init.body);
  assert.equal(body.model, 'claude-haiku-5-5');
  assert.equal(body.system, undefined, 'no Claude Code identity or billing block');
  const result = (await f.runtime.entries(f.id, scope)).entries.find(e => e.role === 'toolResult');
  assert.equal(result.content, `Rails 8.2 is out.\n\nSources:\n- [Rails 8.2 released](${RAILS_POST})`);

  const unset = await fixture(t, [], { deps: { ...scriptedProvider([toolUse('web_search', { query: 'x' }, 'w1'), message('ok')], { provider: 'anthropic-api' }),
    model: { provider: 'anthropic-api', modelId: 'scripted' }, fetch: async () => { throw new Error('no network in tests'); } } });
  await wait(unset.runtime, await unset.runtime.submit(unset.id, { ...scope, requestId: 'a', content: 'x', definition: definition({ model: 'anthropic-api/scripted' }) }));
  const refused = (await unset.runtime.entries(unset.id, scope)).entries.find(e => e.role === 'toolResult');
  assert.equal(refused.content, 'Web search needs the Claude API key; it is not set.');
});

test('web search fails plainly without a credential, or on a model whose provider has no search', async t => {
  const provider = scriptedProvider([toolUse('web_search', { query: 'x' }, 'w1'), message('ok')], { provider: 'anthropic' });
  const signedOut = await fixture(t, [], { deps: { ...provider, model: { provider: 'anthropic', modelId: 'scripted' },
    fetch: async () => { throw new Error('no network in tests'); } } });
  await wait(signedOut.runtime, await signedOut.runtime.submit(signedOut.id, { ...scope, requestId: 'a', content: 'x', definition: definition({ model: 'anthropic/scripted' }) }));
  const refused = (await signedOut.runtime.entries(signedOut.id, scope)).entries.find(e => e.role === 'toolResult');
  assert.equal(refused.isError, true);
  assert.equal(refused.content, 'Web search needs the Claude subscription; it is not signed in.');

  const other = await fixture(t, [toolUse('web_search', { query: 'x' }, 'w1'), message('ok')]);
  await wait(other.runtime, await other.runtime.submit(other.id, { ...scope, requestId: 'b', content: 'x', definition: definition() }));
  const unavailable = (await other.runtime.entries(other.id, scope)).entries.find(e => e.role === 'toolResult');
  assert.equal(unavailable.content, "Web search is not available for this agent's model.");
});

test('a stalled web search ends on its own time limit, not when someone cancels', async t => {
  const provider = scriptedProvider([toolUse('web_search', { query: 'x' }, 'w1'), message('ok')], { provider: 'anthropic' });
  const f = await fixture(t, [], { limits: { requestIdleMs: 1000, maxRetries: 0 }, deps: { ...provider, model: { provider: 'anthropic', modelId: 'scripted' },
    credential: async () => ({ type: 'api_key', key: 'sk-ant-oat01-synthetic-not-a-token' }),
    // The provider never answers: only the request's signal ends it.
    fetch: (url, init) => new Promise((resolve, reject) => {
      // An abort timer does not hold the process open; a live socket would.
      const held = setInterval(() => {}, 1000);
      init.signal.addEventListener('abort', () => { clearInterval(held); reject(init.signal.reason); });
    }) } });
  await wait(f.runtime, await f.runtime.submit(f.id, { ...scope, requestId: 'a', content: 'x', definition: definition({ model: 'anthropic/scripted' }) }));
  const result = (await f.runtime.entries(f.id, scope)).entries.find(e => e.role === 'toolResult');
  assert.equal(result.content, 'Web search took too long, so it stopped.');
});

test('web search on the ChatGPT subscription asks Codex Responses with its web_search tool', async () => {
  const claims = Buffer.from(JSON.stringify({ 'https://api.openai.com/auth': { chatgpt_account_id: 'acct_synthetic' } })).toString('base64url');
  const token = `eyJhbGciOiJub25lIn0.${claims}.signature`;
  const requests = [];
  const fetch = async (url, init) => { requests.push({ url, init }); return sse([
    { type: 'response.created', response: { id: 'resp_1', status: 'in_progress' } },
    { type: 'response.output_item.done', item: { id: 'ws_1', type: 'web_search_call', status: 'completed',
      action: { type: 'search', query: 'rails 8.2', sources: [{ type: 'url', url: RAILS_POST }] } } },
    { type: 'response.output_text.delta', item_id: 'msg_1', delta: 'Rails 8.2 ' },
    { type: 'response.output_text.delta', item_id: 'msg_1', delta: 'is out.' },
    { type: 'response.output_item.done', item: { id: 'msg_1', type: 'message', role: 'assistant', content: [{ type: 'output_text',
      text: 'Rails 8.2 is out.', annotations: [{ type: 'url_citation', start_index: 0, end_index: 17, url: RAILS_POST, title: 'Rails 8.2 released' }] }] } },
    { type: 'response.completed', response: { id: 'resp_1', status: 'completed',
      usage: { input_tokens: 900, input_tokens_details: { cached_tokens: 100 }, output_tokens: 30, total_tokens: 930 } } }]); };
  const found = await searchCodex({ query: 'rails 8.2', token, modelId: 'gpt-6.1-sol', fetch });

  const [{ url, init }] = requests;
  assert.equal(url, 'https://chatgpt.com/backend-api/codex/responses');
  assert.equal(init.headers.authorization, `Bearer ${token}`);
  assert.equal(init.headers['chatgpt-account-id'], 'acct_synthetic');
  const body = JSON.parse(init.body);
  assert.equal(body.model, 'gpt-6.1-sol');
  assert.deepEqual(body.tools, [{ type: 'web_search' }]);
  assert.deepEqual(body.input, [{ role: 'user', content: [{ type: 'input_text', text: body.input[0].content[0].text }] }]);
  assert.equal(body.store, false);
  assert.equal(answerWithSources(found), `Rails 8.2 is out.\n\nSources:\n- [Rails 8.2 released](${RAILS_POST})`);
  assert.deepEqual([found.usage.input, found.usage.cacheRead, found.usage.output], [800, 100, 30]);
});

test('web search on the Google AI Ultra plan asks Google Interactions with google_search, resolves grounding redirects safely, and reports usage', async t => {
  const token = 'synthetic-google-ultra-token';
  const redirect = 'https://vertexaisearch.cloud.google.com/grounding-api-redirect/opaque-token';
  const requests = [];
  const fetch = async (url, init) => {
    requests.push({ url, init });
    if (init.method === 'HEAD') {
      assert.equal(url, redirect);
      assert.equal(init.redirect, 'manual');
      return new Response(null, { status: 302, headers: { location: RAILS_POST } });
    }
    return sse([
      { event_type: 'interaction.created', interaction: { id: '', status: 'in_progress', model: 'gemini-3.5-flash-lite' } },
      { event_type: 'step.start', index: 0, step: { id: 'call_1', type: 'google_search_call', search_type: 'web_search' } },
      { event_type: 'step.delta', index: 0, delta: { type: 'google_search_call', arguments: { queries: ['rails 8.2'] } } },
      { event_type: 'step.stop', index: 0 },
      { event_type: 'step.start', index: 1, step: { call_id: 'call_1', type: 'google_search_result' } },
      { event_type: 'step.delta', index: 1, delta: { type: 'google_search_result', result: [{ search_suggestions: '<div/>' }], is_error: false } },
      { event_type: 'step.stop', index: 1 },
      { event_type: 'step.start', index: 2, step: { type: 'model_output' } },
      { event_type: 'step.delta', index: 2, delta: { type: 'text', text: 'Rails 8.2 ' } },
      { event_type: 'step.delta', index: 2, delta: { type: 'text', text: 'is out.' } },
      { event_type: 'step.delta', index: 2, delta: { type: 'text_annotation_delta', annotations: [
        { start_index: 0, end_index: 17, url: redirect, title: 'rubyonrails.org', type: 'url_citation' },
        { start_index: 0, end_index: 17, url: 'https://example.com/direct', title: 'Direct', type: 'url_citation' },
        // Look-alikes of the redirect: another host, another path, plain http. None is probed.
        { url: 'https://example.com/grounding-api-redirect/x', title: 'Host', type: 'url_citation' },
        { url: 'https://vertexaisearch.cloud.google.com/elsewhere/x', title: 'Path', type: 'url_citation' },
        { url: 'http://vertexaisearch.cloud.google.com/grounding-api-redirect/x', title: 'Plain', type: 'url_citation' }] } },
      { event_type: 'step.stop', index: 2 },
      { event_type: 'interaction.completed', interaction: { id: '', status: 'completed', usage: { total_input_tokens: 900, total_cached_tokens: 100, total_output_tokens: 25, total_thought_tokens: 5, total_tokens: 930 } } },
    ]);
  };
  const provider = scriptedProvider([toolUse('web_search', { query: 'rails 8.2' }, 'toolu_g'), message('Rails 8.2 is out.')], { provider: 'google-ai-ultra', model: { id: 'gemini-4-neon' } });
  const f = await fixture(t, [], { deps: { ...provider, model: { provider: 'google-ai-ultra', modelId: 'gemini-4-neon' },
    credential: async name => (name === 'google-ai-ultra' ? { type: 'api_key', key: token } : undefined), fetch } });
  const sub = await f.runtime.submit(f.id, { ...scope, requestId: 'g1', content: 'is rails 8.2 out?', definition: definition({ model: 'google-ai-ultra/gemini-4-neon' }) });
  assert.equal((await wait(f.runtime, sub)).status, 'done');
  const postReq = requests.find(r => r.init.method === 'POST');
  assert.equal(postReq.url, 'https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota');
  assert.equal(postReq.init.headers.authorization, `Bearer ${token}`);
  const body = JSON.parse(postReq.init.body);
  assert.equal(body.model, 'gemini-3.5-flash-lite');
  assert.equal(body.store, false);
  assert.equal(body.stream, true);
  assert.deepEqual(body.tools, [{ type: 'google_search' }]);
  assert.deepEqual(body.input, [{ type: 'user_input', content: [{ type: 'text', text: body.input[0].content[0].text }] }]);
  // Only the vertexaisearch redirect URL gets a HEAD request; direct URLs are never probed.
  assert.equal(requests.filter(r => r.init.method === 'HEAD').length, 1);
  const result = (await f.runtime.entries(f.id, scope)).entries.find(e => e.role === 'toolResult' && e.toolName === 'web_search');
  assert.ok(!result.isError);
  assert.equal(result.content, `Rails 8.2 is out.\n\nSources:\n- [rubyonrails.org](${RAILS_POST})\n- [Direct](https://example.com/direct)\n- [Host](https://example.com/grounding-api-redirect/x)\n- [Path](https://vertexaisearch.cloud.google.com/elsewhere/x)\n- [Plain](http://vertexaisearch.cloud.google.com/grounding-api-redirect/x)`);
  const usage = await f.runtime.harness.snapshot(UsageDoc, f.id, ctx);
  assert.deepEqual([usage.tools.web_search.input, usage.tools.web_search.cacheRead, usage.tools.web_search.output], [800, 100, 30]);
});

test('web search on Google AI Ultra refuses when signed out, on non-http redirect targets falls back, and surfaces stream errors', async t => {
  const signedOutProvider = scriptedProvider([toolUse('web_search', { query: 'x' }, 'w1'), message('ok')], { provider: 'google-ai-ultra', model: { id: 'gemini-4-neon' } });
  const signedOut = await fixture(t, [], { deps: { ...signedOutProvider, model: { provider: 'google-ai-ultra', modelId: 'gemini-4-neon' },
    fetch: async () => { throw new Error('no network in tests'); } } });
  await wait(signedOut.runtime, await signedOut.runtime.submit(signedOut.id, { ...scope, requestId: 'a', content: 'x', definition: definition({ model: 'google-ai-ultra/gemini-4-neon' }) }));
  const refused = (await signedOut.runtime.entries(signedOut.id, scope)).entries.find(e => e.role === 'toolResult');
  assert.equal(refused.isError, true);
  assert.equal(refused.content, 'Web search needs the Google AI Ultra plan; it is not signed in.');

  const redirect = 'https://vertexaisearch.cloud.google.com/grounding-api-redirect/opaque-bad';
  const badRedirectProvider = scriptedProvider([toolUse('web_search', { query: 'x' }, 'w2'), message('ok')], { provider: 'google-ai-ultra', model: { id: 'gemini-4-neon' } });
  const badRedirect = await fixture(t, [], { deps: { ...badRedirectProvider, model: { provider: 'google-ai-ultra', modelId: 'gemini-4-neon' },
    credential: async () => ({ type: 'api_key', key: 'synthetic-google-ultra-token' }),
    fetch: async (url, init) => init.method === 'HEAD' ? new Response(null, { status: 302, headers: { location: 'javascript:alert(1)' } }) : sse([
      { event_type: 'step.delta', index: 0, delta: { type: 'text', text: 'Answer.' } },
      { event_type: 'step.delta', index: 0, delta: { type: 'text_annotation_delta', annotations: [{ url: redirect, title: 'Site', type: 'url_citation' }] } },
      { event_type: 'interaction.completed', interaction: { status: 'completed', usage: { total_input_tokens: 10, total_output_tokens: 5 } } },
    ]) } });
  await wait(badRedirect.runtime, await badRedirect.runtime.submit(badRedirect.id, { ...scope, requestId: 'b', content: 'x', definition: definition({ model: 'google-ai-ultra/gemini-4-neon' }) }));
  const kept = (await badRedirect.runtime.entries(badRedirect.id, scope)).entries.find(e => e.role === 'toolResult');
  assert.ok(!kept.isError);
  assert.equal(kept.content, `Answer.\n\nSources:\n- [Site](${redirect})`);

  const errProvider = scriptedProvider([toolUse('web_search', { query: 'x' }, 'w3'), message('ok')], { provider: 'google-ai-ultra', model: { id: 'gemini-4-neon' } });
  const failed = await fixture(t, [], { deps: { ...errProvider, model: { provider: 'google-ai-ultra', modelId: 'gemini-4-neon' },
    credential: async () => ({ type: 'api_key', key: 'synthetic-google-ultra-token' }),
    fetch: async () => sse([{ event_type: 'error', error: { message: 'boom' } }]) } });
  await wait(failed.runtime, await failed.runtime.submit(failed.id, { ...scope, requestId: 'c', content: 'x', definition: definition({ model: 'google-ai-ultra/gemini-4-neon' }) }));
  const err = (await failed.runtime.entries(failed.id, scope)).entries.find(e => e.role === 'toolResult');
  assert.equal(err.isError, true);
  assert.equal(err.content, 'Web search failed while the provider was answering.');
});

test('a provider usage limit leaves the sidecar as rate_limited, other model errors as model_error', async () => {
  const { failureReason } = await import('../runtime.mjs');
  assert.equal(failureReason(undefined), null);
  assert.equal(failureReason({ reason: 'model_error', detail: '429 {"type":"error","error":{"type":"rate_limit_error"}}' }), 'rate_limited');
  assert.equal(failureReason({ reason: 'model_error', detail: 'overloaded' }), 'model_error');
  assert.equal(failureReason({ reason: 'turn_limit', detail: '3 turns' }), 'turn_limit');
});

test('Google AI Ultra web search throws when interaction.completed reports status failed', async () => {
  const fetch = async () => sse([
    { event_type: 'step.delta', index: 0, delta: { type: 'text', text: 'Partial answer.' } },
    { event_type: 'interaction.completed', interaction: { status: 'failed' } },
  ]);
  await assert.rejects(
    searchGoogleAiUltra({ query: 'status check', token: 'synthetic-token', fetch }),
    /Web search failed while the provider was answering\./
  );
});

test('Google AI Ultra grounding redirect HEAD enforces the 3 s timeout via AbortSignal without real waiting', async () => {
  const redirect = 'https://vertexaisearch.cloud.google.com/grounding-api-redirect/slow-item';
  const observedMs = [];
  const timeoutController = new AbortController();
  let headSignalAborted = false;
  const fetch = async (url, init) => {
    if (init.method === 'HEAD') {
      assert.equal(url, redirect);
      assert.ok(init.signal, 'HEAD request must receive a timeout signal');
      assert.equal(init.signal.aborted, false);
      timeoutController.abort(new DOMException('redirect timed out', 'TimeoutError'));
      headSignalAborted = init.signal.aborted;
      throw init.signal.reason ?? new Error('signal did not abort');
    }
    return sse([
      { event_type: 'step.delta', index: 0, delta: { type: 'text', text: 'Answer.' } },
      { event_type: 'step.delta', index: 0, delta: { type: 'text_annotation_delta', annotations: [
        { url: redirect, title: 'Slow', type: 'url_citation' }] } },
      { event_type: 'interaction.completed', interaction: { status: 'completed', usage: { total_input_tokens: 10, total_output_tokens: 5 } } },
    ]);
  };
  const found = await searchGoogleAiUltra({
    query: 'slow redirect',
    token: 'synthetic-token',
    fetch,
    timeoutSignal: ms => { observedMs.push(ms); return timeoutController.signal; },
  });
  assert.deepEqual(observedMs, [3000]);
  assert.equal(headSignalAborted, true, 'HEAD signal must abort when the 3 s redirect timeout fires');
  assert.equal(found.sources.length, 1);
  assert.equal(found.sources[0].url, redirect, 'timed-out redirect falls back to raw URL');
});

test('Google AI Ultra web search caps resolved citations at SOURCES (8) before probing redirects', async () => {
  const annotations = Array.from({ length: 12 }, (_, i) => ({
    url: `https://vertexaisearch.cloud.google.com/grounding-api-redirect/item-${i}`,
    title: `Source ${i}`,
    type: 'url_citation',
  }));
  const headUrls = [];
  const fetch = async (url, init) => {
    if (init.method === 'HEAD') {
      headUrls.push(url);
      const id = url.split('item-')[1];
      return new Response(null, { status: 302, headers: { location: `https://source-${id}.example.test/page` } });
    }
    return sse([
      { event_type: 'step.delta', index: 0, delta: { type: 'text', text: 'Many results.' } },
      { event_type: 'step.delta', index: 0, delta: { type: 'text_annotation_delta', annotations } },
      { event_type: 'interaction.completed', interaction: { status: 'completed', usage: { total_input_tokens: 20, total_output_tokens: 10 } } },
    ]);
  };
  const found = await searchGoogleAiUltra({ query: 'many sources', token: 'synthetic-token', fetch });
  assert.equal(headUrls.length, 8, 'must probe at most SOURCES (8) redirects');
  assert.equal(found.sources.length, 8);
  assert.equal(found.sources[0].url, 'https://source-0.example.test/page');
  assert.equal(found.sources[7].url, 'https://source-7.example.test/page');
});

test('web search logs a grounding redirect check failure whole', async t => {
  const errors = [];
  t.mock.method(console, 'error', line => errors.push(String(line)));
  const token = 'synthetic-search-secret-token';
  const redirect = 'https://vertexaisearch.cloud.google.com/grounding-api-redirect/opaque-secret-id';
  const fetch = async (_url, init) => {
    if (init.method === 'HEAD') throw Object.assign(new TypeError(`head failed ${redirect} ${token}`), { cause: { code: 'ECONNRESET' } });
    return sse([
      { event_type: 'step.delta', index: 0, delta: { type: 'text', text: 'Answer.' } },
      { event_type: 'step.delta', index: 0, delta: { type: 'text_annotation_delta', annotations: [{ url: redirect, title: 'Src', type: 'url_citation' }] } },
      { event_type: 'interaction.completed', interaction: { status: 'completed', usage: { total_input_tokens: 10, total_output_tokens: 5 } } },
    ]);
  };
  const found = await searchGoogleAiUltra({ query: 'redirect fail', token, fetch });
  assert.equal(found.sources[0].url, redirect);
  assert.ok(errors.includes(`web-search: grounding redirect check failed: TypeError: head failed ${redirect} ${token} (cause: [object Object] (ECONNRESET))`), errors.join('\n'));
});
