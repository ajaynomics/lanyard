// Named Claude routes (claude-routes.mjs): two made-up lenders on real Unix
// sockets, each lending another account's token, and Anthropic stood in for
// inside this process, refusing an account at its limit with HTTP 429.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { LiveDoc } from '@earendil-works/pi-durable';
import * as sidecar from '../runtime.mjs';
import { createRuntime, productionModels } from '../runtime.mjs';
import { createServer } from '../server.mjs';
import { subscriptionCustody } from '../claude-subscription.mjs';
import { lendingServer, borrowedCustody, lendPath } from '../subscription-lending.mjs';
import http from 'node:http';
import { readFileSync } from 'node:fs';
import * as claudeRoutes from '../claude-routes.mjs';
import { claudeRouteList, resetOf, PROBE_MS, LENDER_RETRY_MS } from '../claude-routes.mjs';
import { digest } from '../state.mjs';
import { eventually, privateDir } from './processes.mjs';

const SECRET = 'r'.repeat(40);
// A real response's anthropic-ratelimit-unified-* headers (fixtures/anthropic-unified-headers.json).
const { _source, ...REAL } = JSON.parse(readFileSync(new URL('./fixtures/anthropic-unified-headers.json', import.meta.url), 'utf8'));
// The same at a usage limit, as a 429 carries them: the overall status rejected, resetting at
// `reset` (epoch seconds), or with no usable reset when none is given.
const limitedHeaders = reset => ({ ...REAL, 'anthropic-ratelimit-unified-status': 'rejected', 'anthropic-ratelimit-unified-reset': String(reset ?? 0) });
const HOUR = 60 * 60 * 1000;
const scope = { actorId: 'alice', workspaceId: 'one' };
const token = name => `sk-ant-oat01-${name}-padding`;
const accountOf = bearer => /sk-ant-oat01-([a-z0-9@.-]+)-padding/.exec(bearer ?? '')?.[1] ?? 'none';

// A lender per account: its own grant answers with its token, or, signed out
// there, the lender answers 503 subscription_unavailable.
async function lenders(t, names, clock, gone = []) {
  const dir = await privateDir('claude-routes-');
  const state = { signedOut: new Set(), empty: new Set(), asked: [] };
  const paths = {};
  for (const name of names) {
    paths[name] = join(dir, `${name}.sock`);
    if (gone.includes(name)) continue;
    const custody = {
      async accessToken() { state.asked.push(name); if (state.signedOut.has(name)) throw Error('signed out'); return state.empty.has(name) ? '' : token(name); },
      async status() { return { expiresAt: new Date(clock.now + 10 * HOUR).toISOString() }; },
      async start() { throw Error('a borrower never asks a lender to sign in'); }
    };
    const lender = lendingServer({ socketPath: paths[name], secret: SECRET, custody, lender: name });
    await lender.listen();
    t.after(() => lender.close());
  }
  return { state, paths };
}

const sse = events => events.map(([event, data]) => `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`).join('');
const usage = { input_tokens: 3, output_tokens: 1 };
const reply = (model, blocks, stop) => new Response(sse([
  ['message_start', { type: 'message_start', message: { id: stop === 'tool_use' ? 'msg_tool' : 'msg_1', type: 'message', role: 'assistant',
    model, content: [], stop_reason: null, usage } }],
  ...blocks.flatMap((block, index) => [
    ['content_block_start', { type: 'content_block_start', index, content_block: block.type === 'text' ? { type: 'text', text: '' } : { ...block, input: {} } }],
    ['content_block_delta', { type: 'content_block_delta', index, delta: block.type === 'text' ? { type: 'text_delta', text: block.text }
      : { type: 'input_json_delta', partial_json: JSON.stringify(block.input) } }],
    ['content_block_stop', { type: 'content_block_stop', index }]]),
  ['message_delta', { type: 'message_delta', delta: { stop_reason: stop }, usage }],
  ['message_stop', { type: 'message_stop' }]
]), { headers: { 'content-type': 'text/event-stream' } });

// Anthropic's Messages endpoint. An account in `limited` is refused with 429,
// with the reset it maps to (epoch seconds) when one is given; one in `fails`
// gets that response instead. A turn's first answer may be a tool call, every
// later one the reply.
function anthropic(t) {
  const seen = { calls: [], limited: new Map(), fails: new Map(), toolFirst: false };
  const passThrough = globalThis.fetch;
  globalThis.fetch = async (input, init = {}) => {
    const url = new URL(typeof input === 'string' || input instanceof URL ? input : input.url);
    if (seen.tokens && url.href === 'https://platform.claude.com/v1/oauth/token') return seen.tokens(JSON.parse(init.body));
    if (!url.href.startsWith('https://api.anthropic.com/v1/messages')) throw new Error(`unexpected request to ${url.href}`);
    const body = JSON.parse(init.body);
    const headers = new Headers(init.headers ?? input.headers);
    const account = accountOf(headers.get('authorization'));
    seen.calls.push(account);
    const intercepted = seen.inspect?.(body, headers);
    if (intercepted) return intercepted;
    if (seen.limited.has(account)) {
      const reset = seen.limited.get(account);
      return new Response(JSON.stringify({ type: 'error', error: { type: 'rate_limit_error', message: 'usage limit reached' } }),
        { status: 429, headers: { 'content-type': 'application/json', ...limitedHeaders(reset) } });
    }
    if (seen.fails.has(account)) return seen.fails.get(account)();
    if (seen.toolFirst) {
      seen.toolFirst = false;
      return reply(body.model, [{ type: 'tool_use', id: 'toolu_1', name: 'note', input: { key: 'dentist' } }], 'tool_use');
    }
    return reply(body.model, [{ type: 'text', text: `Answered on ${account}` }], 'end_turn');
  };
  t.after(() => { globalThis.fetch = passThrough; });
  return seen;
}

function definition(claudeRoute, { model = 'anthropic/claude-sonnet-5-5', thinkingLevel = 'off', capabilities = [], instructions = 'You are a fixture agent.' } = {}) {
  const body = { instructions, model, thinkingLevel, capabilities,
    tools: [{ name: 'note', description: 'Save a note', parameters: { type: 'object', properties: { key: { type: 'string' } } } }],
    ...(claudeRoute ? { claudeRoute } : {}) };
  return { ...body, digest: digest(body) };
}

// own: the agent's own Claude sign-in, which Rails hands with each model request and search (modelCredential).
async function setup(t, names = ['main', 'spare'], { gone, anthropicApiKey, own, compaction } = {}) {
  const clock = { now: Date.now() };
  const { state, paths } = await lenders(t, names, clock, gone);
  const api = anthropic(t);
  const logged = [];
  t.mock.method(console, 'error', line => { logged.push(String(line)); });
  const cwd = await privateDir('claude-routes-run-');
  const routes = names.map(name => `${name}=${paths[name]}`).join(',');
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { maxRetries: 0, frameIntervalMs: 5 }, ...(compaction ? { compaction } : {}),
    ...(anthropicApiKey ? { anthropicApiKey } : { claudeRoutes: { routes, secret: SECRET } }) }, {
    authorize: async requested => ({ ...requested, allowed: true, cwd, ...(own && 'gateway' in requested ? { modelCredential: { kind: 'claude_sub', key: own } } : {}) }),
    invoke: async () => ({ status: 'done', result: { saved: true } }), frame: async () => {}, now: () => clock.now });
  t.after(() => runtime.close());
  const conversation = async (claudeRoute, modelOptions) => {
    const { id } = await runtime.create({ ...scope, requestId: `create-${claudeRoute ?? 'default'}-${Math.random()}` });
    let n = 0;
    const run = async (content = 'Remember my dentist') => {
      const submitted = await runtime.submit(id, { ...scope, requestId: `r-${++n}`, content, definition: definition(claudeRoute, modelOptions) });
      const outcome = await (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
      const entries = (await runtime.entries(id, scope)).entries;
      const view = await runtime.snapshot(id, scope);
      return { status: outcome.status, reply: entries.filter(entry => entry.role === 'assistant').at(-1)?.content, failure: view.failure };
    };
    return { id, run };
  };
  const routesView = async () => (await runtime.subscriptions.anthropic.status()).routes;
  return { clock, state, api, logged, runtime, conversation, routesView };
}

test('Opus subscription turns send selected effort at the top level, not as a final message', async t => {
  const f = await setup(t);
  const wires = [];
  const model = 'anthropic/claude-opus-5-5';
  const opus = await f.conversation('main', { model, thinkingLevel: 'medium' });
  let rejected = 0;
  f.api.inspect = body => {
    wires.push(body);
    if (body.messages.at(-1)?.role !== 'user') {
      rejected++;
      return new Response(JSON.stringify({ type: 'error', error: { type: 'invalid_request_error', message: 'fixture requires a terminal user role' } }),
        { status: 400, headers: { 'content-type': 'application/json' } });
    }
  };
  assert.equal((await opus.run('standalone fixture')).status, 'done', `invalid tail HTTP 400 count: ${rejected}`);
  const first = wires.shift();
  assert.deepEqual(first.messages.map(message => message.role), ['user']);
  assert.equal(first.output_config.effort, 'medium');
  assert.equal(first.thinking.type, 'adaptive');

  const stored = await f.runtime.harness.conversation(opus.id, ctx);
  await stored.commit(tx => tx.appendEntry(opus.id, { kind: 'app.message',
    data: { phone: true, requestId: 'voice-call:10:held' },
    model: [{ role: 'user', content: 'fixture legacy raw input', timestamp: 1 }] }), ctx);
  f.api.toolFirst = true;
  assert.equal((await opus.run('take a fixture note')).status, 'done');
  assert.equal(wires.length, 2);
  for (const wire of wires) {
    assert.equal(wire.output_config.effort, 'medium');
    assert.equal(wire.messages.at(-1).role, 'user');
    assert.doesNotMatch(JSON.stringify(wire.messages), /fixture legacy raw input/);
  }
  const followUp = wires.at(-1);
  assert.deepEqual(followUp.thread, { type: 'continue', previous_message_id: 'msg_tool' });
  assert.equal(followUp.messages.at(-1).content[0].type, 'tool_result');
  assert.equal(followUp.messages.at(-1).content[0].tool_use_id, 'toolu_1');
  assert.deepEqual(f.api.calls, ['main', 'main', 'main']);
  assert.equal(rejected, 0);

  f.api.inspect = body => { wires.push(body); };
  const sonnet = await f.conversation('main', { thinkingLevel: 'medium' });
  assert.equal((await sonnet.run()).status, 'done');
  assert.equal(wires.at(-1).model, 'claude-sonnet-5-5');
  assert.equal(wires.at(-1).messages.at(-1).output_config.effort, 'medium');

  await f.runtime.phoneSummary(opus.id, { ...scope, requestId: 'voice-call-summary:10',
    transcript: 'fixture isolated summary input', model, thinkingLevel: 'medium', claudeRoute: 'main' });
  assert.equal(wires.length, 4, 'the isolated summary makes one attempt');
  assert.equal(wires.at(-1).model, 'claude-opus-5-5');
  assert.equal(wires.at(-1).messages.at(-1).output_config.effort, 'medium');
});

// The summary is asked in the conversation's own request (agent/patches.mjs), so it must be encoded as the turns are:
// effort at the top level, with the same thinking, system prompt and tools, or it misses the cache.
test('an Opus subscription summary is encoded as its turns are, so it reads their cache', async t => {
  const f = await setup(t, ['main'], { compaction: { keepRecentTokens: 1, reserveTokens: 1500, backgroundTokens: 0 } });
  const wires = [];
  f.api.inspect = body => { wires.push(body); };
  const opus = await f.conversation('main', { model: 'anthropic/claude-opus-5-5', thinkingLevel: 'medium' });
  for (const words of ['first', 'second']) assert.equal((await opus.run(words)).status, 'done');
  // The first turn is sent whole; the second continues it on Anthropic's side, without its system prompt and tools.
  const [turn, continued] = wires;
  assert.equal(continued.thread?.type, 'continue');
  await f.runtime.compact(opus.id, { ...scope, requestId: 'c-1' });
  await eventually(async () => (await f.runtime.entries(opus.id, scope)).entries.some(entry => entry.role === 'summary'));
  const summary = wires.at(-1);
  assert.match(JSON.stringify(summary.messages.at(-1)), /Create a structured context checkpoint summary/);
  assert.equal(summary.output_config?.effort, 'medium');
  assert.ok(!summary.messages.some(message => message.output_config), 'no effort marker in the messages');
  assert.deepEqual(summary.thinking, turn.thinking);
  assert.deepEqual(summary.system, turn.system);
  assert.deepEqual(summary.tools, turn.tools);
  assert.ok(turn.tools.length > 0 && turn.system.length > 1, 'its own instructions and tools, not only the billing line');
  // It is written from what came before the kept reply, so it can't continue from that reply: sent whole, a thread of its own.
  assert.equal(summary.thread?.type, 'create');
  assert.deepEqual(summary.messages.map(message => message.role), ['user', 'assistant', 'user', 'user']);
});

test('Opus with an API key keeps its existing effort encoding', async t => {
  const f = await setup(t, [], { anthropicApiKey: 'synthetic-api-key' });
  let wire;
  f.api.inspect = body => { wire = body; };
  const opus = await f.conversation(undefined, { model: 'anthropic/claude-opus-5-5', thinkingLevel: 'medium' });
  assert.equal((await opus.run()).status, 'done');
  assert.equal(wire.model, 'claude-opus-5-5');
  assert.equal(wire.messages.at(-1).output_config.effort, 'medium');
});

// Opus and Sonnet 5.6 run at the effort the agent asks, sent explicitly, and with adaptive thinking, never a budget
// (a budget is a 400 on 5.6). On the subscription, install's or the agent's own, it goes at the top level as Opus 5.5's does.
for (const model of ['claude-opus-5-6', 'claude-sonnet-5-6']) {
  for (const own of [undefined, token('own')]) test(`${model} on ${own ? 'its own' : 'the install\'s'} subscription sends effort high at the top level and no thinking budget`, async t => {
    const f = await setup(t, undefined, { own });
    let wire;
    f.api.inspect = body => { wire = body; };
    const agent = await f.conversation('main', { model: `anthropic/${model}`, thinkingLevel: 'high' });
    assert.equal((await agent.run()).status, 'done');
    assert.equal(wire.model, model);
    assert.equal(wire.output_config?.effort, 'high', 'at the top level');
    assert.ok(!wire.messages.some(message => message.output_config), 'no effort marker in the messages');
    assert.deepEqual(f.api.calls, [own ? 'own' : 'main']);
    assert.equal(wire.thinking.type, 'adaptive');
    assert.equal(wire.thinking.budget_tokens, undefined);
  });

  test(`${model} with an API key sends effort high and no thinking budget`, async t => {
    const f = await setup(t, [], { anthropicApiKey: 'synthetic-api-key' });
    let wire;
    f.api.inspect = body => { wire = body; };
    const agent = await f.conversation(undefined, { model: `anthropic/${model}`, thinkingLevel: 'high' });
    assert.equal((await agent.run()).status, 'done');
    assert.equal(wire.model, model);
    // Pi's encoding: the level is the last message's, over a fixed one at the top.
    assert.equal(wire.messages.at(-1).output_config?.effort, 'high');
    assert.equal(wire.thinking.type, 'adaptive');
    assert.equal(wire.thinking.budget_tokens, undefined);
  });
}

// Anthropic's rule for Claude 5.6, stood in for: a thinking block is bound to the history it was thought after, and sent
// back after any other it is a 400, unless the request asks, with the beta, to drop it. The stand-in is the documented
// rule, not proof of what the real endpoint answers.
function bindsThinking(f) {
  const bound = new Map(), requests = [];
  const historyBefore = (body, index) => JSON.stringify([body.system, body.messages.slice(0, index)],
    (key, value) => key === 'cache_control' ? undefined : key === 'content' && typeof value === 'string' ? [{ type: 'text', text: value }] : value);
  f.api.inspect = (body, headers) => {
    const drops = body.thinking?.block_binding?.prefix_mismatch_behavior === 'drop_block' &&
      (headers.get('anthropic-beta') ?? '').split(',').map(beta => beta.trim()).includes('thinking-binding-controls-2026-08-01');
    const changed = body.messages.some((message, index) => Array.isArray(message.content) && message.content.some(block =>
      block.type === 'thinking' && bound.get(block.signature) !== historyBefore(body, index)));
    requests.push({ body, changed, drops });
    if (changed && !drops) return new Response(JSON.stringify({ type: 'error', error: { type: 'invalid_request_error',
      message: 'thinking blocks must follow the history they were generated after' } }), { status: 400, headers: { 'content-type': 'application/json' } });
    const signature = `signature-${requests.length}`;
    bound.set(signature, historyBefore(body, body.messages.length));
    return new Response(sse([
      ['message_start', { type: 'message_start', message: { id: `msg_${requests.length}`, type: 'message', role: 'assistant', model: body.model, content: [], stop_reason: null, usage } }],
      ['content_block_start', { type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '', signature: '' } }],
      ['content_block_delta', { type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: 'A fixture thought.' } }],
      ['content_block_delta', { type: 'content_block_delta', index: 0, delta: { type: 'signature_delta', signature } }],
      ['content_block_stop', { type: 'content_block_stop', index: 0 }],
      ['content_block_start', { type: 'content_block_start', index: 1, content_block: { type: 'text', text: '' } }],
      ['content_block_delta', { type: 'content_block_delta', index: 1, delta: { type: 'text_delta', text: 'Answered.' } }],
      ['content_block_stop', { type: 'content_block_stop', index: 1 }],
      ['message_delta', { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage }],
      ['message_stop', { type: 'message_stop' }]
    ]), { headers: { 'content-type': 'text/event-stream' } });
  };
  return requests;
}

for (const model of ['claude-opus-5-6', 'claude-sonnet-5-6']) for (const own of [undefined, token('own')]) {
  test(`${model} on ${own ? 'its own' : 'the install\'s'} subscription answers a thread whose opening prompt changed after it had thought`, async t => {
    const f = await setup(t, undefined, { own });
    const requests = bindsThinking(f);
    const options = { model: `anthropic/${model}`, thinkingLevel: 'high', instructions: 'Your name is Ada.\n\nPlan trips.' };
    const agent = await f.conversation('main', options);
    assert.equal((await agent.run('first')).status, 'done');
    options.instructions = 'Your name is Bea.\n\nPlan trips.';
    const second = await agent.run('second');
    assert.ok(requests.at(-1).changed, 'the thinking went back after a changed prompt');
    assert.deepEqual([second.status, second.reply], ['done', 'Answered.'], JSON.stringify(second.failure));
    assert.equal(requests.at(-1).body.output_config.effort, 'high', 'effort still at the top level');
  });
}

test('Opus 5.5 on the subscription is asked as before, with nothing about dropping thinking', async t => {
  const f = await setup(t);
  let wire;
  f.api.inspect = (body, headers) => { wire = { body, beta: headers.get('anthropic-beta') }; };
  const opus = await f.conversation('main', { model: 'anthropic/claude-opus-5-5', thinkingLevel: 'high' });
  assert.equal((await opus.run()).status, 'done');
  assert.equal(wire.body.thinking.type, 'adaptive');
  assert.equal(wire.body.thinking.block_binding, undefined);
  assert.doesNotMatch(wire.beta, /thinking-binding-controls/);
});

test('the setting is an ordered list of named sockets, checked at boot', () => {
  assert.deepEqual(claudeRouteList('main=/srv/lending/main.sock, spare=/srv/lending/spare.sock'),
    [{ name: 'main', socketPath: '/srv/lending/main.sock' }, { name: 'spare', socketPath: '/srv/lending/spare.sock' }]);
  assert.deepEqual(claudeRouteList('owner@example.test=/a.sock'), [{ name: 'owner@example.test', socketPath: '/a.sock' }]);
  assert.deepEqual(claudeRouteList(`${'a'.repeat(31)}.=/a.sock`).map(route => route.name), [`${'a'.repeat(31)}.`]);
  for (const bad of ['', 'main', 'main=relative.sock', 'Main=/a.sock', '1main=/a.sock', '@main=/a.sock', '.main=/a.sock',
    '-main=/a.sock', 'main_two=/a.sock', 'main+two=/a.sock', 'main/two=/a.sock', 'main two=/a.sock',
    `${'a'.repeat(32)}.=/a.sock`, 'main=/a.sock,main=/b.sock'])
    assert.throws(() => claudeRouteList(bad), /claude_routes_invalid/, bad);
  assert.throws(() => productionModels({ claudeRoutes: { routes: 'main=/a.sock', secret: 'short' } }), /claude_lending_invalid/);
  assert.throws(() => productionModels({ claudeRoutes: { routes: 'main=/a.sock', secret: SECRET }, claudeBorrow: { socketPath: '/b.sock', secret: SECRET } }),
    /claude_routes_ambiguous/);
  assert.equal(productionModels({ claudeRoutes: { routes: 'main=/a.sock', secret: SECRET } }).subscriptions.anthropic.borrowed, true);
});

test('a 429\'s reset is read from a real response\'s unified headers: a rejected window\'s own reset, else the overall one, epoch seconds, only ahead', () => {
  const headers = changes => new Headers({ ...REAL, ...changes });
  const before = () => Date.parse('2026-11-17T07:08:00Z');
  const reset5h = Number(REAL['anthropic-ratelimit-unified-5h-reset']) * 1000, reset7d = Number(REAL['anthropic-ratelimit-unified-7d-reset']) * 1000;
  assert.equal(resetOf(headers({}), before), null, 'allowed everywhere: no limit, no reset');
  assert.equal(resetOf(headers({ 'anthropic-ratelimit-unified-status': 'rejected' }), before), Number(REAL['anthropic-ratelimit-unified-reset']) * 1000);
  assert.equal(resetOf(headers({ 'anthropic-ratelimit-unified-status': 'rejected', 'anthropic-ratelimit-unified-7d-status': 'rejected' }), before), reset7d,
    'a rejected window resets at its own time');
  assert.equal(resetOf(headers({ 'anthropic-ratelimit-unified-5h-status': 'rejected', 'anthropic-ratelimit-unified-7d-status': 'rejected' }), before),
    Math.max(reset5h, reset7d), 'both rejected: the later');
  assert.equal(resetOf(headers({ 'anthropic-ratelimit-unified-status': 'rejected' }), () => reset5h + 1000), null, 'a reset already past is no reset');
  assert.equal(resetOf(new Headers({ 'retry-after': '60' }), before), null, 'Retry-After is not read; the extension does not');
});

test('a usage limit mid-turn falls back to the next route, and no reply is lost; the switch is logged and shown', async t => {
  const f = await setup(t);
  f.api.toolFirst = true;
  const person = await f.conversation();
  // The first request (a tool call) goes through on main; main then hits its limit.
  const original = globalThis.fetch;
  let calls = 0;
  globalThis.fetch = async (...args) => { if (++calls === 2) f.api.limited.set('main', Math.floor((f.clock.now + HOUR) / 1000)); return original(...args); };
  const turn = await person.run();
  assert.equal(turn.status, 'done', JSON.stringify([turn, f.api.calls, f.logged]));
  assert.equal(turn.reply, 'Answered on spare');
  assert.equal(turn.failure, null);
  assert.deepEqual(f.api.calls, ['main', 'main', 'spare']);
  assert.match(f.logged.join('\n'), /Claude route main refused \(HTTP 429\), resets .*; calls go to the next route/);
  assert.doesNotMatch(f.logged.join('\n'), /sk-ant|\.sock/);
  const view = await f.routesView();
  assert.deepEqual(view.map(route => [route.name, route.state, route.fallback]), [['main', 'limited', false], ['spare', 'active', true]]);
  assert.equal(view[0].resetAt, new Date(Math.floor((f.clock.now + HOUR) / 1000) * 1000).toISOString());
  assert.deepEqual(new Set(f.state.asked), new Set(['main', 'spare']), 'only the sockets were asked; no sign-in anywhere');
});

// Every route at its usage limit is no model failure: the person is told (rate_limited), each capped route is logged
// once (claude_route_capped), and nothing goes to GlitchTip as a failed model turn (GlitchTip #2601). The failed turn still keeps its class and route for counting.
test('a usage limit on every route is told and logged once per route, never reported as a failed model turn', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.limited.set('main', Math.floor((f.clock.now + HOUR) / 1000));
  f.api.limited.set('spare', Math.floor((f.clock.now + HOUR) / 1000));
  const failed = /model turn failed/;
  const capped = name => f.logged.filter(line => new RegExp(`Claude (?:\\S+ )?route ${name} capped \\(HTTP 429\\)`).test(line)).length;

  for (const attempt of [1, 2]) {
    const turn = await person.run();
    assert.deepEqual(turn.failure, { reason: 'rate_limited' }, `turn ${attempt}`);
    assert.equal(f.logged.filter(line => failed.test(line)).length, 0, `turn ${attempt} reported a failed model turn:\n${f.logged.join('\n')}`);
    assert.equal(capped('main'), 1, `turn ${attempt}: main capped once:\n${f.logged.join('\n')}`);
    assert.equal(capped('spare'), 1, `turn ${attempt}: spare capped once:\n${f.logged.join('\n')}`);
  }
  const turn = (await f.runtime.entries(person.id, scope)).entries.filter(entry => entry.role === 'assistant').at(-1);
  assert.equal(turn.errorClass, 'rate_limited');
  assert.match(turn.route, /^anthropic\//);
});

test('calls stay on the fallback until the first route\'s reset time, then go back to it', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.limited.set('main', Math.floor((f.clock.now + HOUR) / 1000));
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(f.api.calls, ['main', 'spare']);
  f.clock.now += PROBE_MS / 2;
  assert.equal((await person.run()).reply, 'Answered on spare', 'before the reset, main is not asked');
  assert.deepEqual(f.api.calls, ['main', 'spare', 'spare']);
  // Even past PROBE_MS (15m), a known reset time must not be re-probed until it passes.
  f.clock.now += PROBE_MS;
  assert.equal((await person.run()).reply, 'Answered on spare', 'past PROBE_MS but still before reset, main is still skipped');
  f.clock.now += PROBE_MS;
  assert.equal((await person.run()).reply, 'Answered on spare', 'two PROBE_MS intervals before reset still skip main');
  assert.deepEqual(f.api.calls, ['main', 'spare', 'spare', 'spare', 'spare']);
  f.api.limited.delete('main');
  f.clock.now += HOUR;
  assert.equal((await person.run()).reply, 'Answered on main');
  assert.match(f.logged.join('\n'), /Claude route main's limit reset at .*; calls go to it again/);
  assert.deepEqual((await f.routesView()).map(route => route.state), ['active', 'standby']);
});

test('with no reset time given, a later call probes the first route and goes back once it answers', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.limited.set('main', null);
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.equal((await f.routesView())[0].resetAt, null);
  f.clock.now += PROBE_MS - 1000;
  assert.equal((await person.run()).reply, 'Answered on spare');
  // The probe still refused: once more on the fallback, and the next probe later.
  f.clock.now += 2000;
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(f.api.calls, ['main', 'spare', 'spare', 'main', 'spare']);
  f.api.limited.delete('main');
  f.clock.now += PROBE_MS;
  assert.equal((await person.run()).reply, 'Answered on main');
  assert.match(f.logged.join('\n'), /Claude route main answers again; calls go to it again/);
  assert.equal((await person.run()).reply, 'Answered on main');
});

test('a lender\'s 503 subscription_unavailable falls back the same way, asking nobody to sign in', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.state.signedOut.add('main');
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(f.api.calls, ['spare']);
  assert.match(f.logged.join('\n'), /Claude route main refused \(lender 503 subscription_unavailable\)/);
});

test('only a 429 the call saw, not "429" in an error\'s words, marks a route limited', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  const failing = (status, type, message) => () => new Response(JSON.stringify({ type: 'error', error: { type, message } }),
    { status, headers: { 'content-type': 'application/json' } });
  for (const [status, type] of [[400, 'invalid_request_error'], [500, 'api_error']]) {
    f.api.fails.set('main', failing(status, type, `request 429 of the batch failed (HTTP ${status})`));
    const turn = await person.run();
    assert.notEqual(turn.status, 'done', JSON.stringify(turn));
    assert.deepEqual(f.api.calls, ['main'], `a ${status} is not asked again on the next route`);
    assert.doesNotMatch(f.logged.join('\n'), /refused/);
    assert.deepEqual((await f.routesView()).map(route => route.state), ['active', 'standby'], `a ${status} leaves main in use`);
    f.api.calls.length = 0;
  }
  f.api.fails.delete('main');
  f.api.limited.set('main', null);
  assert.equal((await person.run()).reply, 'Answered on spare', 'a real 429 still falls back');
  assert.deepEqual(f.api.calls, ['main', 'spare']);
  assert.deepEqual((await f.routesView()).map(route => route.state), ['limited', 'active']);
});

test('a failed fallback is told to the person plainly, not left hanging', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.limited.set('main', null);
  f.api.limited.set('spare', null);
  const limited = await person.run();
  assert.equal(limited.status, 'unanswered');
  assert.deepEqual(limited.failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls, ['main', 'spare'], 'each route once, no more');

  // Every route at its limit: the first is asked once, and the person told.
  assert.deepEqual((await person.run()).failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls, ['main', 'spare', 'main']);

  // Main limited, the spare's lender signed out.
  const other = await setup(t);
  const someone = await other.conversation();
  other.api.limited.set('main', null);
  other.state.signedOut.add('spare');
  const signedOut = await someone.run();
  assert.equal(signedOut.status, 'unanswered');
  assert.deepEqual(signedOut.failure, { reason: 'rate_limited' }, 'every route refused: the limit, never a missing sign-in');
  assert.deepEqual(other.api.calls, ['main'], 'nothing sent without a token, and never on another route\'s');
});

test('one request tries every route in turn: a 429, then a lender\'s 503, then a route that answers', async t => {
  const f = await setup(t, ['main', 'spare', 'third']);
  const person = await f.conversation();
  f.api.limited.set('main', null);
  f.state.signedOut.add('spare');
  const turn = await person.run();
  assert.equal(turn.status, 'done', JSON.stringify([turn, f.api.calls, f.logged]));
  assert.equal(turn.reply, 'Answered on third');
  assert.deepEqual(f.api.calls, ['main', 'third'], 'spare gave no token, so nothing was sent on it');
  assert.deepEqual((await f.routesView()).map(route => route.state), ['limited', 'limited', 'active']);
});

test('one request goes past a lender whose socket is absent: a 429, then no socket at all, then a route that answers', async t => {
  const f = await setup(t, ['main', 'spare', 'third'], { gone: ['spare'] });
  const person = await f.conversation();
  f.api.limited.set('main', null);
  const turn = await person.run();
  assert.equal(turn.status, 'done', JSON.stringify([turn, f.api.calls, f.logged]));
  assert.equal(turn.reply, 'Answered on third');
  assert.deepEqual(f.api.calls, ['main', 'third'], 'nothing was sent without spare\'s token');
  assert.match(f.logged.join('\n'), /Claude route spare refused \(lender socket ENOENT\)/);
  assert.doesNotMatch(f.logged.join('\n'), /\.sock/);
});

// A lent token gone stale (the lender has just issued a new one) is refused with 401. That route is refused for the
// call, which goes on to the next route, never back to the same one; the stale token isn't kept.
const unauthorized = () => new Response(JSON.stringify({ type: 'error', error: { type: 'authentication_error', message: 'invalid bearer token' } }),
  { status: 401, headers: { 'content-type': 'application/json' } });

test('a 401 on a lent route moves the call to the next route, and the route is held', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.fails.set('main', unauthorized);
  const turn = await person.run();
  assert.equal(turn.status, 'done', JSON.stringify([turn, f.api.calls]));
  assert.equal(turn.reply, 'Answered on spare');
  assert.deepEqual(f.api.calls, ['main', 'spare'], 'the refused route once, never again for this call');
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(f.api.calls, ['main', 'spare', 'spare'], 'held: the next call goes straight to the spare');
  assert.ok(f.logged.some(line => line.includes('Claude route main refused (HTTP 401)')), 'the switch is logged');

  // The lender's fresh token: once the hold lapses, main borrows afresh, not the stale token it was refused with.
  f.api.fails.delete('main');
  const borrowed = f.state.asked.filter(name => name === 'main').length;
  f.clock.now += LENDER_RETRY_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on main');
  assert.equal(f.state.asked.filter(name => name === 'main').length, borrowed + 1, 'the lender is asked again');
});

test('a 403 on a lent route moves the call to the next route too', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.fails.set('main', () => new Response(JSON.stringify({ type: 'error', error: { type: 'permission_error', message: 'not allowed' } }),
    { status: 403, headers: { 'content-type': 'application/json' } }));
  const turn = await person.run();
  assert.equal(turn.reply, 'Answered on spare', JSON.stringify([turn, f.api.calls]));
  assert.ok(f.logged.some(line => line.includes('Claude route main refused (HTTP 403)')), 'the switch is logged');
});

test('a 401 on every route fails the call once each, and nothing loops', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.fails.set('main', unauthorized);
  f.api.fails.set('spare', unauthorized);
  const turn = await person.run();
  assert.equal(turn.status, 'unanswered');
  assert.deepEqual(f.api.calls, ['main', 'spare'], 'each route once');
});

test('when every route refuses, the person is told the limit once, and nothing loops', async t => {
  const f = await setup(t, ['main', 'spare', 'third']);
  const person = await f.conversation();
  for (const name of ['main', 'spare', 'third']) f.api.limited.set(name, null);
  const turn = await person.run();
  assert.equal(turn.status, 'unanswered');
  assert.deepEqual(turn.failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls, ['main', 'spare', 'third'], 'each route once');
  assert.deepEqual((await person.run()).failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls, ['main', 'spare', 'third', 'main'], 'all at their limit: the first is asked once');
});

test('a fallback whose socket nobody answers is told plainly too', async t => {
  const f = await setup(t, ['main', 'spare'], { gone: ['spare'] });
  const person = await f.conversation();
  f.api.limited.set('main', null);
  const turn = await person.run();
  assert.equal(turn.status, 'unanswered');
  assert.deepEqual(turn.failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls, ['main']);
});

test('every route held at its usage limit, and the soonest one\'s lender then answers 503: the turn ends at the limit, never as not configured', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.limited.set('main', null);
  f.api.limited.set('spare', null);
  assert.deepEqual((await person.run()).failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls, ['main', 'spare']);

  // Past the borrowed token's keep, still inside both holds: the soonest is asked to lend again.
  f.clock.now += PROBE_MS / 2;
  f.state.signedOut.add('main');
  f.state.asked.length = 0;
  const turn = await person.run();
  assert.equal(turn.status, 'unanswered');
  assert.deepEqual(turn.failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls, ['main', 'spare'], 'nothing sent with no token');
  assert.deepEqual(f.state.asked, ['main'], 'only the soonest route\'s lender is asked, once');
});

test('a last route whose lender has no sign-in at all still ends as a missing credential', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.limited.set('main', null);
  f.state.empty.add('spare');
  const turn = await person.run();
  assert.equal(turn.status, 'unanswered');
  assert.deepEqual(turn.failure, { reason: 'credential_missing' });
});

// With every route held, a call goes where it may soonest answer: never back
// to the first route just because it is first, while its known reset is days
// away and another's is unknown.
test('every route held: the next call goes to one with no known reset, the one held longest, never the first by order alone', async t => {
  const f = await setup(t, ['main', 'spare', 'third']);
  const person = await f.conversation();
  f.api.limited.set('main', Math.floor((f.clock.now + 2 * 24 * HOUR) / 1000));
  f.api.limited.set('spare', null);
  f.api.limited.set('third', null);
  assert.deepEqual((await person.run()).failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls, ['main', 'spare', 'third']);

  f.clock.now += 1000;
  assert.deepEqual((await person.run()).failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls.slice(3), ['spare'], 'not main, held two days; spare and third tie, so the install\'s order');

  f.clock.now += 1000;
  f.api.limited.delete('third');
  const turn = await person.run();
  assert.equal(turn.reply, 'Answered on third', JSON.stringify([turn, f.api.calls, f.logged]));
  assert.deepEqual(f.api.calls.slice(4), ['third'], 'third was held longest of those with no known reset');
});

// A lender that is down for a moment is asked again soon; an account at its
// usage limit is not, as asking it again changes nothing.
const HALF_MINUTE = 30 * 1000;
test('a lender\'s 503 is asked again after half a minute, while a 429 with no reset keeps its longer hold', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.state.signedOut.add('main');
  assert.equal((await person.run()).reply, 'Answered on spare');
  f.state.signedOut.delete('main');
  f.clock.now += HALF_MINUTE + 1000;
  assert.equal((await person.run()).reply, 'Answered on main', JSON.stringify([f.api.calls, f.logged]));

  const g = await setup(t);
  const someone = await g.conversation();
  g.api.limited.set('main', null);
  assert.equal((await someone.run()).reply, 'Answered on spare');
  g.api.limited.delete('main');
  g.clock.now += HALF_MINUTE + 1000;
  assert.equal((await someone.run()).reply, 'Answered on spare', 'a 429 is held PROBE_MS, not half a minute');
});

test('two agents use their own sockets; the exact route label appears in status and logs', async t => {
  const owner = 'owner@example.test';
  const f = await setup(t, ['main', owner]);
  const onMain = await f.conversation('main');
  const onOwner = await f.conversation(owner);
  const unnamed = await f.conversation('elsewhere');
  assert.equal((await onOwner.run()).reply, `Answered on ${owner}`);
  assert.equal((await onMain.run()).reply, 'Answered on main');
  assert.equal((await unnamed.run()).reply, 'Answered on main', 'a route this sidecar has not got leaves the install\'s order');
  assert.deepEqual(f.api.calls, [owner, 'main', 'main']);
  f.api.limited.set(owner, null);
  assert.equal((await onOwner.run()).reply, 'Answered on main');
  assert.deepEqual(f.api.calls, [owner, 'main', 'main', owner, 'main']);
  assert.deepEqual(await f.routesView(), [
    { name: 'main', state: 'active', fallback: false, resetAt: null },
    { name: owner, state: 'limited', fallback: false, resetAt: null }]);
  assert.deepEqual(f.logged.filter(line => line.startsWith('sidecar: Claude route ')),
    [`sidecar: Claude route ${owner} refused (HTTP 429); calls go to the next route`]);
  const output = JSON.stringify([await f.runtime.subscriptions.anthropic.status(), f.logged]);
  assert.doesNotMatch(output, /sk-ant|\.sock/);
  assert.ok(!output.includes(SECRET));
});

// An install that lends its own account and routes its own calls: its own
// sign-in, made before it boots, sealed in its file; a lender of another
// account as `main`; and its own lend socket as a route, `home`. Anthropic's
// token endpoint is stood in for: a sign-in issues `home`'s token, expiring in
// `expiresIn` seconds, and a refresh `homenew`'s, unless refreshes fail.
const VAULT_KEY = 'a'.repeat(64);
const granted = name => new Response(JSON.stringify({ access_token: token(name), refresh_token: `sk-ant-ort01-${name}-padding`,
  expires_in: 36000, token_type: 'Bearer' }), { headers: { 'content-type': 'application/json' } });

async function lendingInstall(t, { order = ['main', 'home'], expiresIn = 36000, server = true, holdRefresh = false } = {}) {
  const clock = { now: Date.now() };
  const { state, paths } = await lenders(t, ['main'], clock);
  const cwd = await privateDir('claude-routes-lend-');
  const file = join(cwd, 'claude-subscription.json');
  const api = anthropic(t);
  let onStarted, releaseRefresh;
  const startedRefresh = new Promise(resolve => { onStarted = resolve; });
  const refreshGate = new Promise(resolve => { releaseRefresh = resolve; });
  const refresh = { count: 0, fails: false, started: startedRefresh, release: releaseRefresh };
  api.tokens = async body => {
    if (body.grant_type === 'authorization_code') {
      const response = granted('home');
      return new Response(JSON.stringify({ ...(await response.json()), expires_in: expiresIn }), { headers: { 'content-type': 'application/json' } });
    }
    refresh.count++;
    refresh.refreshed = body.refresh_token;
    if (holdRefresh && refresh.count === 1) { onStarted(); await refreshGate; }
    return refresh.fails ? new Response(JSON.stringify({ error: 'server_error' }), { status: 500, headers: { 'content-type': 'application/json' } })
      : granted('homenew');
  };
  const own = subscriptionCustody({ file, vaultKey: VAULT_KEY, environment: 'test' });
  const started = await own.start((await own.status()).version);
  const signInState = new URL(started.data.authorizationUrl).searchParams.get('state');
  await own.finish({ id: started.data.pending.id, code: `c#${signInState}` }, started.data.version);
  const logged = [];
  t.mock.method(console, 'error', line => { logged.push(String(line)); });
  const lendSocket = join(cwd, 'lend.sock');
  paths.home = lendSocket;
  const config = { storePath: join(cwd, 'state.sqlite'), sidecarToken: 'synthetic-sidecar-token-123', railsToken: 'different-rails-token',
    limits: { maxRetries: 0, frameIntervalMs: 5 },
    claudeSubscription: { file, vaultKey: VAULT_KEY, environment: 'test' },
    claudeLend: { socketPath: lendSocket, secret: SECRET, lender: 'home' },
    claudeRoutes: { routes: order.map(name => `${name}=${paths[name]}`).join(','), secret: SECRET } };
  const dependencies = { authorize: async requested => ({ ...requested, allowed: true, cwd }), invoke: async () => ({ status: 'done', result: { saved: true } }),
    frame: async () => {}, now: () => clock.now };
  // Without the server, nothing listens on the lend socket.
  let runtime;
  if (server) {
    const app = await createServer(config, dependencies);
    t.after(() => app.close());
    assert.deepEqual(app.readiness(), { ready: true });
    await app.listen(0);
    runtime = app.runtime;
  } else {
    runtime = await createRuntime(config, dependencies);
    t.after(() => runtime.close());
  }
  let n = 0;
  const conversation = async () => {
    const { id } = await runtime.create({ ...scope, requestId: `create-${++n}` });
    return async () => {
      const submitted = await runtime.submit(id, { ...scope, requestId: `r-${++n}`, content: 'Remember my dentist', definition: definition() });
      const outcome = await (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);
      return { status: outcome.status, reply: (await runtime.entries(id, scope)).entries.filter(entry => entry.role === 'assistant').at(-1)?.content };
    };
  };
  const run = await conversation();
  // Another install borrowing this one's account, asking afresh each time.
  const borrowed = () => borrowedCustody({ socketPath: lendSocket, secret: SECRET }).accessToken();
  const lendAnswer = () => get(lendSocket, lendPath('anthropic'), `Bearer ${SECRET}`);
  return { clock, state, api, logged, run, conversation, borrowed, lendAnswer, refresh, lendSocket };
}

const get = (socketPath, path, authorization) => new Promise((resolve, reject) => {
  http.request({ socketPath, path, headers: { authorization } }, response => {
    let text = ''; response.on('data', chunk => { text += chunk; }); response.on('end', () => resolve({ status: response.statusCode, body: JSON.parse(text) }));
  }).on('error', reject).end();
});

test('an install with claude routes still lends its own account, and its own calls go through the routes in order, one being its own lend socket', async t => {
  const f = await lendingInstall(t);
  assert.equal(await f.borrowed(), token('home'), 'the lend socket serves the install\'s own account, not a route\'s');
  assert.equal((await f.run()).reply, 'Answered on main', 'its own calls go to the first route');
  assert.deepEqual(f.state.asked, ['main']);
  f.api.limited.set('main', null);
  assert.equal((await f.run()).reply, 'Answered on home', 'then to its own account, the route named for its lend socket');
  assert.deepEqual(f.api.calls, ['main', 'main', 'home']);
});

test('falling back past the first route, on a 429 or a 503, does not stop the lending', async t => {
  const limited = await lendingInstall(t);
  limited.api.limited.set('main', null);
  assert.equal((await limited.run()).reply, 'Answered on home');
  assert.equal(await limited.borrowed(), token('home'));

  const signedOut = await lendingInstall(t);
  signedOut.state.signedOut.add('main');
  assert.equal((await signedOut.run()).reply, 'Answered on home');
  assert.deepEqual(signedOut.api.calls, ['home']);
  assert.equal(await signedOut.borrowed(), token('home'));
});

test('lending still needs a sign-in of its own, and routes still never go with borrowing', async t => {
  const cwd = await privateDir('claude-routes-refused-');
  const base = { storePath: join(cwd, 'state.sqlite'), sidecarToken: 'synthetic-sidecar-token-123', railsToken: 'different-rails-token',
    claudeLend: { socketPath: join(cwd, 'lend.sock'), secret: SECRET } };
  const callbacks = { authorize: async requested => ({ ...requested, allowed: true, cwd }), invoke: async () => ({ status: 'done', result: {} }) };
  const routesOnly = await createServer({ ...base, claudeRoutes: { routes: `main=${join(cwd, 'main.sock')}`, secret: SECRET } }, callbacks);
  assert.deepEqual(routesOnly.readiness(), { ready: false, reason: 'claude_lending_invalid' }, 'no sign-in of its own to lend');
  await routesOnly.close();
  const borrowing = await createServer({ ...base, claudeSubscription: { file: join(cwd, 'claude-subscription.json'), vaultKey: VAULT_KEY, environment: 'test' },
    claudeRoutes: { routes: `main=${join(cwd, 'main.sock')}`, secret: SECRET }, claudeBorrow: { socketPath: join(cwd, 'other.sock'), secret: SECRET } }, callbacks);
  assert.deepEqual(borrowing.readiness(), { ready: false, reason: 'claude_routes_ambiguous' });
  await borrowing.close();
  assert.throws(() => productionModels({ claudeSubscription: { file: '/x/c.json', vaultKey: VAULT_KEY, environment: 'test' },
    claudeRoutes: { routes: 'main=/a.sock', secret: SECRET }, claudeBorrow: { socketPath: '/b.sock', secret: SECRET } }), /claude_routes_ambiguous/);
});

test('one refresher: lends and the install\'s own calls at the token\'s end share one refresh, and all get the new token', async t => {
  const f = await lendingInstall(t, { order: ['home', 'main'], expiresIn: 120, holdRefresh: true });
  const runs = await Promise.all([f.conversation(), f.conversation(), f.conversation()]);
  const pending = Promise.all([
    Promise.all(Array.from({ length: 6 }, () => f.borrowed())),
    Promise.all(runs.map(run => run()))]);
  await f.refresh.started;
  await new Promise(resolve => setImmediate(resolve));
  f.refresh.release();
  const [lent, answered] = await pending;
  assert.equal(f.refresh.count, 1, 'exactly one refresh');
  assert.equal(f.refresh.refreshed, 'sk-ant-ort01-home-padding');
  assert.deepEqual(new Set(lent), new Set([token('homenew')]));
  assert.deepEqual(answered.map(turn => turn.reply), Array(3).fill('Answered on homenew'));
  assert.deepEqual(new Set(f.api.calls), new Set(['homenew']));
});

test('no loop: a route that is the install\'s own lend socket uses its grant directly, never through that socket', async t => {
  const f = await lendingInstall(t, { order: ['home', 'main'], server: false });
  assert.equal((await f.run()).reply, 'Answered on home', 'answered on its own account with nothing listening on its lend socket');
  assert.deepEqual(f.api.calls, ['home']);
  assert.deepEqual(f.state.asked, [], 'and no other account asked');
});

test('a failed refresh: borrowers get 503, and own calls move to the next route by its socket alone', async t => {
  const f = await lendingInstall(t, { order: ['home', 'main'], expiresIn: 120 });
  f.refresh.fails = true;
  assert.deepEqual(await f.lendAnswer(), { status: 503, body: { error: 'subscription_unavailable', lender: 'home' } });
  assert.equal((await f.run()).reply, 'Answered on main');
  assert.deepEqual(f.api.calls, ['main']);
  assert.deepEqual(f.state.asked, ['main'], 'main was only asked on its socket');
  assert.ok(f.refresh.count >= 1);
  assert.equal(f.refresh.refreshed, 'sk-ant-ort01-home-padding', 'only the install\'s own grant was ever refreshed');
  assert.deepEqual(await f.lendAnswer(), { status: 503, body: { error: 'subscription_unavailable', lender: 'home' } });
});

// ---- web search, on the same routes as the agent's model calls

// What Anthropic streams for one web search (web-search.mjs), its answer naming the account it ran on.
const searched = account => new Response(sse([
  ['message_start', { type: 'message_start', message: { id: 'msg_s', type: 'message', role: 'assistant', model: 'claude-haiku-5-5', content: [], usage } }],
  ['content_block_start', { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }],
  ['content_block_delta', { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: `Searched on ${account}` } }],
  ['content_block_stop', { type: 'content_block_stop', index: 0 }],
  ['message_delta', { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage }],
  ['message_stop', { type: 'message_stop' }]]), { headers: { 'content-type': 'text/event-stream' } });

// The agent asks for one web search, then answers. The search's own request is
// told apart by its web_search tool, and answered by `search(account)`; a model
// call on an account at its limit gets its 429. `between` runs as the search
// is asked for: time passing, a lender going away. `claudeRoute`: the agent's own.
async function searching(f, { between = () => {}, search = searched, claudeRoute } = {}) {
  let asked = false;
  f.api.inspect = body => {
    const account = f.api.calls.at(-1);
    if (body.tools?.some(tool => tool.type === 'web_search_20250305')) return search(account);
    if (asked || f.api.limited.has(account)) return undefined;
    asked = true;
    between();
    return reply(body.model, [{ type: 'tool_use', id: 'toolu_s', name: 'web_search', input: { query: 'rails 8.2' } }], 'tool_use');
  };
  const { id } = await f.runtime.create({ ...scope, requestId: `create-search-${Math.random()}` });
  const submitted = await f.runtime.submit(id, { ...scope, requestId: 'search', content: 'what is new in rails',
    definition: definition(claudeRoute, { capabilities: ['web_search'] }) });
  await (await f.runtime.harness.submission(submitted.id, ctx)).wait(ctx);
  return (await f.runtime.entries(id, scope)).entries.find(entry => entry.role === 'toolResult' && entry.toolName === 'web_search');
}

test('an agent with a working model credential and no separate sign-in can search: past a lender whose socket is absent, as its model calls go', async t => {
  const f = await setup(t, ['main', 'spare'], { gone: ['main'] });
  // The turn's model call went past main; the search comes after main's hold, as it may.
  const result = await searching(f, { between: () => { f.clock.now += LENDER_RETRY_MS + 1000; } });
  assert.equal(result.isError, undefined, result.content);
  assert.match(result.content, /^Searched on spare/);
  assert.match(f.logged.join('\n'), /Claude route main refused \(lender socket ENOENT\)/);
});

test('a web search with every Claude route\'s lender unreachable says so, not that nobody is signed in', async t => {
  const f = await setup(t, ['main', 'spare'], { gone: ['main'] });
  // Past the few minutes a borrowed token is kept (subscription-lending.mjs KEEP_MS), so spare's lender is asked again.
  const result = await searching(f, { between: () => { f.clock.now += 6 * 60 * 1000; f.state.signedOut.add('spare'); } });
  assert.equal(result.isError, true);
  assert.equal(result.content, 'Web search failed: the credential lender is unreachable on every Claude route.');
});

test('an agent\'s own sign-in, handed by Rails, is what it searches on, even with Claude routes: no lender is asked', async t => {
  const f = await setup(t, ['main', 'spare'], { own: token('own') });
  const result = await searching(f);
  assert.equal(result.content, 'Searched on own');
  assert.deepEqual(f.state.asked, [], 'a route\'s lender was asked');
});

test('a web search goes on the agent\'s own Claude route, as its model calls do, not the chain\'s head', async t => {
  const f = await setup(t, ['main', 'spare']);
  const result = await searching(f, { claudeRoute: 'spare' });
  assert.equal(result.content, 'Searched on spare');
  assert.equal(f.api.calls.includes('main'), false, `asked on main: ${f.api.calls}`);
});

test('a web search refused at a route\'s usage limit (429) is answered on the next route, and the first is held', async t => {
  const f = await setup(t, ['main', 'spare']);
  const limitedSearch = account => account === 'main'
    ? new Response(JSON.stringify({ type: 'error', error: { type: 'rate_limit_error', message: 'usage limit reached' } }),
      { status: 429, headers: { 'content-type': 'application/json', ...limitedHeaders(null) } })
    : searched(account);
  const result = await searching(f, { search: limitedSearch });
  assert.equal(result.content, 'Searched on spare');
  assert.equal((await f.routesView()).find(route => route.name === 'main').state, 'limited');
});

test('a web search refused with a stale lent token (401) is answered on the next route, and the first is held', async t => {
  const f = await setup(t, ['main', 'spare']);
  const result = await searching(f, { search: account => account === 'main' ? unauthorized() : searched(account) });
  assert.equal(result.content, 'Searched on spare');
  assert.equal((await f.routesView()).find(route => route.name === 'main').state, 'limited');
});

test('a web search on a route with no token says nobody is signed in, and is neither sent nor tried on the next route', async t => {
  const f = await setup(t, ['main', 'spare']);
  let before;
  // Past the borrowed token's keep, main's lender lends nothing.
  const result = await searching(f, { between: () => { f.clock.now += 6 * 60 * 1000; f.state.empty.add('main'); before = f.api.calls.length; } });
  assert.equal(result.content, 'Web search needs the Claude subscription; it is not signed in.');
  assert.equal(f.api.calls.slice(before).some(account => account !== 'main'), false, `went on to another route: ${f.api.calls.slice(before)}`);
  assert.equal(f.api.calls.slice(before).includes('none'), false, 'sent with no token');
});

test('a held route that answers a web search is held no longer', async t => {
  const f = await setup(t, ['main', 'spare']);
  f.api.limited.set('main', null);
  // main is held for its 429; its probe comes due before the search, and only the search may answer on it.
  const result = await searching(f, {
    between: () => { f.clock.now += PROBE_MS + 1000; f.api.limited.delete('main'); },
    search: account => { f.api.fails.set('main', () => new Response('{}', { status: 500 })); return searched(account); } });
  assert.equal(result.content, 'Searched on main');
  assert.notEqual((await f.routesView()).find(route => route.name === 'main').state, 'limited');
});

test('typed Claude route refusals carry explicit error classes and classify without regex text matching', async t => {
  const { RouteRefusalError, UsageLimitError, CredentialMissingError, TokenRejectedError,
    USAGE_LIMIT_REFUSAL, CREDENTIAL_MISSING_REFUSAL, TOKEN_REJECTED_REFUSAL } = claudeRoutes;
  const { failureReason, summaryFailureReason } = sidecar;
  assert.equal(typeof RouteRefusalError, 'function');
  assert.equal(typeof UsageLimitError, 'function');
  assert.equal(typeof CredentialMissingError, 'function');
  assert.equal(typeof TokenRejectedError, 'function');
  assert.equal(typeof summaryFailureReason, 'function');

  const limitErr = new UsageLimitError('main');
  const missingErr = new CredentialMissingError('spare');
  const rejectedErr = new TokenRejectedError('spare', 401);
  assert.ok(limitErr instanceof RouteRefusalError);
  assert.ok(missingErr instanceof RouteRefusalError);
  assert.ok(rejectedErr instanceof RouteRefusalError);
  assert.equal(limitErr.reason, 'rate_limited');
  assert.equal(missingErr.reason, 'credential_missing');
  assert.equal(rejectedErr.reason, 'credential_missing');
  assert.equal(rejectedErr.status, 401);

  // None of the typed refusal markers may rely on legacy error-text regexes.
  for (const code of [USAGE_LIMIT_REFUSAL, CREDENTIAL_MISSING_REFUSAL, TOKEN_REJECTED_REFUSAL]) {
    assert.equal(typeof code, 'string');
    assert.doesNotMatch(code, /\b429\b|rate[_ ]limit/i);
    assert.doesNotMatch(code, /^Provider is not configured:/);
  }
  assert.equal(failureReason({ reason: 'model_error', detail: USAGE_LIMIT_REFUSAL }), 'rate_limited');
  assert.equal(failureReason({ reason: 'model_error', detail: CREDENTIAL_MISSING_REFUSAL }), 'credential_missing');
  assert.equal(failureReason({ reason: 'model_error', detail: TOKEN_REJECTED_REFUSAL }), 'credential_missing');
  assert.equal(summaryFailureReason(`Summarization failed: ${USAGE_LIMIT_REFUSAL}`), 'rate_limited');

  // Every route refused with 429 -> typed USAGE_LIMIT_REFUSAL in LiveDoc, classified as rate_limited.
  const f = await setup(t);
  const p1 = await f.conversation();
  f.api.limited.set('main', null);
  f.api.limited.set('spare', null);
  const t1 = await p1.run();
  assert.deepEqual(t1.failure, { reason: 'rate_limited' });
  assert.equal((await f.runtime.harness.snapshot(LiveDoc, p1.id, ctx)).runFailure.detail, USAGE_LIMIT_REFUSAL);

  // Last route lender 503 -> typed USAGE_LIMIT_REFUSAL, classified as rate_limited.
  const g = await setup(t);
  const p2 = await g.conversation();
  g.api.limited.set('main', null);
  g.state.signedOut.add('spare');
  const t2 = await p2.run();
  assert.deepEqual(t2.failure, { reason: 'rate_limited' });
  assert.equal((await g.runtime.harness.snapshot(LiveDoc, p2.id, ctx)).runFailure.detail, USAGE_LIMIT_REFUSAL);

  // Last route lender has no sign-in -> typed CREDENTIAL_MISSING_REFUSAL, classified as credential_missing.
  const h = await setup(t);
  const p3 = await h.conversation();
  h.api.limited.set('main', null);
  h.state.empty.add('spare');
  const t3 = await p3.run();
  assert.deepEqual(t3.failure, { reason: 'credential_missing' });
  assert.equal((await h.runtime.harness.snapshot(LiveDoc, p3.id, ctx)).runFailure.detail, CREDENTIAL_MISSING_REFUSAL);
  // Reported as the refusal it is, not the 429 an earlier route saw (guardedModels).
  assert.match(h.logged.join('\n'), /model turn failed: class=credential_missing status=429 route=anthropic\/claude-sonnet-5-5/);

  // Every route rejects lent token with 401 or 403 -> typed TOKEN_REJECTED_REFUSAL, classified as credential_missing.
  for (const status of [401, 403]) {
    const r = await setup(t);
    const p = await r.conversation();
    const deny = () => new Response(JSON.stringify({ type: 'error', error: { type: 'auth_error', message: 'denied' } }),
      { status, headers: { 'content-type': 'application/json' } });
    r.api.fails.set('main', deny);
    r.api.fails.set('spare', deny);
    const turn = await p.run();
    assert.equal(turn.status, 'unanswered');
    assert.deepEqual(turn.failure, { reason: 'credential_missing' }, `every route HTTP ${status} ends credential_missing`);
    assert.equal((await r.runtime.harness.snapshot(LiveDoc, p.id, ctx)).runFailure.detail, TOKEN_REJECTED_REFUSAL);
    assert.deepEqual(r.api.calls, ['main', 'spare']);
  }
});

const forbidden = () => new Response(JSON.stringify({ type: 'error', error: { type: 'permission_error', message: 'not allowed' } }),
  { status: 403, headers: { 'content-type': 'application/json' } });
const loudErrors = lines => lines.filter(line => line.startsWith('sidecar: ERROR:'));
// A route's 429 cap: expected, so logged once per episode but neither loud nor reported (GlitchTip 2538).
const cappedLines = lines => lines.filter(line => /^sidecar: Claude \w+ route \S+ capped \(HTTP 429\)/.test(line));

test('three consecutive 401 refusals on a borrowed route log once loudly at error level without leaking the token', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.fails.set('main', unauthorized);

  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(loudErrors(f.logged), [], 'not loud on 1st refusal');

  f.clock.now += LENDER_RETRY_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(loudErrors(f.logged), [], 'not loud on 2nd refusal');

  f.clock.now += LENDER_RETRY_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on spare');
  const afterThird = loudErrors(f.logged);
  assert.equal(afterThird.length, 1, `expected 1 loud error after 3rd refusal, got: ${JSON.stringify(f.logged)}`);
  assert.match(afterThird[0], /sidecar: ERROR:.*borrowed.*main.*HTTP 401/);
  assert.doesNotMatch(afterThird[0], /sk-ant|\.sock/);
  assert.ok(!afterThird[0].includes(SECRET));

  f.clock.now += LENDER_RETRY_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.equal(loudErrors(f.logged).length, 1, 'logged once, not repeated on 4th refusal');
});

test('three consecutive 403 refusals on a route log once loudly with HTTP 403, while 429s do not', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.fails.set('main', forbidden);

  for (let i = 0; i < 2; i++) {
    assert.equal((await person.run()).reply, 'Answered on spare');
    assert.deepEqual(loudErrors(f.logged), [], `not loud on refusal ${i + 1}`);
    f.clock.now += LENDER_RETRY_MS + 1;
  }
  assert.equal((await person.run()).reply, 'Answered on spare');
  const afterThird = loudErrors(f.logged);
  assert.equal(afterThird.length, 1, `expected 1 loud error after 3rd 403, got: ${JSON.stringify(f.logged)}`);
  assert.match(afterThird[0], /sidecar: ERROR:.*borrowed.*main.*HTTP 403/);
  assert.doesNotMatch(afterThird[0], /sk-ant|\.sock/);
  assert.ok(!afterThird[0].includes(SECRET));

  f.clock.now += LENDER_RETRY_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.equal(loudErrors(f.logged).length, 1, 'logged once, not repeated on 4th 403');

  // Three consecutive 429 usage-limit refusals never emit the repeated 401/403 broken sign-in error,
  // and log the capped route once per cap episode, never loudly, without leaking tokens or sockets.
  const g = await setup(t);
  const someone = await g.conversation();
  g.api.limited.set('main', null);
  for (let i = 0; i < 3; i++) {
    assert.equal((await someone.run()).reply, 'Answered on spare');
    g.clock.now += PROBE_MS + 1;
  }
  assert.deepEqual(loudErrors(g.logged), [], '429s are never loud');
  const cappedErrors = cappedLines(g.logged);
  assert.equal(cappedErrors.length, 1, `429s are logged once per cap episode, got: ${JSON.stringify(g.logged)}`);
  assert.match(cappedErrors[0], /sidecar: Claude borrowed route main capped \(HTTP 429\)/);
  assert.doesNotMatch(cappedErrors[0], /sign-in may be broken|refused \d+ times in a row|sk-ant|\.sock/);
  assert.ok(!cappedErrors[0].includes(SECRET));
});

test('a capped route with a known reset alerts once, skips past PROBE_MS, and alerts again if capped anew after reset', async t => {
  const f = await setup(t);
  const person = await f.conversation('main');
  const reset1 = Math.floor((f.clock.now + 2 * HOUR) / 1000);
  f.api.limited.set('main', reset1);

  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(loudErrors(f.logged), [], 'a cap is never loud');
  const firstAlerts = cappedLines(f.logged);
  assert.equal(firstAlerts.length, 1, `expected 1 capped line, got: ${JSON.stringify(f.logged)}`);
  assert.match(firstAlerts[0], new RegExp(`sidecar: Claude borrowed route main capped \\(HTTP 429\\), resets ${new Date(reset1 * 1000).toISOString().replace('.', '\\.')}`));
  assert.doesNotMatch(firstAlerts[0], /sk-ant|\.sock/);
  assert.ok(!firstAlerts[0].includes(SECRET));

  // Past PROBE_MS, main is still skipped and no duplicate alert is emitted.
  f.clock.now += PROBE_MS + 1000;
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(f.api.calls, ['main', 'spare', 'spare']);
  assert.equal(cappedLines(f.logged).length, 1);

  // After reset passes, settle() clears the cap; a fresh 429 triggers a fresh alert.
  f.clock.now = reset1 * 1000 + 1000;
  const reset2 = Math.floor((f.clock.now + HOUR) / 1000);
  f.api.limited.set('main', reset2);
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(f.api.calls, ['main', 'spare', 'spare', 'main', 'spare']);
  assert.equal(cappedLines(f.logged).length, 2, 'reset clears cap state so a new cap episode alerts again');
});

test('a route capped without a reset alerts again only after it answers and is capped anew', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.limited.set('main', null);

  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.equal(cappedLines(f.logged).length, 1);

  f.clock.now += PROBE_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.equal(cappedLines(f.logged).length, 1, 'still capped: no duplicate alert');

  // Route answers again: clears cap state.
  f.api.limited.delete('main');
  f.clock.now += PROBE_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on main');
  assert.equal(cappedLines(f.logged).length, 1);

  // Fresh cap after recovery alerts once more.
  f.api.limited.set('main', null);
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.equal(cappedLines(f.logged).length, 2, 'recovery clears cap state so a later 429 alerts again');
});

test('every route held with known resets: the next call picks the route whose reset is soonest', async t => {
  const f = await setup(t, ['main', 'spare']);
  const person = await f.conversation();
  f.api.limited.set('main', Math.floor((f.clock.now + 5 * HOUR) / 1000));
  f.api.limited.set('spare', Math.floor((f.clock.now + HOUR) / 1000));
  assert.deepEqual((await person.run()).failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls, ['main', 'spare']);

  f.clock.now += 1000;
  assert.deepEqual((await person.run()).failure, { reason: 'rate_limited' });
  assert.deepEqual(f.api.calls.slice(2), ['spare'], 'spare resets in 1h vs main in 5h, so spare is tried first');
});

test('three consecutive 401/403 refusals on the install\'s own route log once loudly naming own and status', async t => {
  for (const [status, responder] of [[401, unauthorized], [403, forbidden]]) {
    const f = await lendingInstall(t, { order: ['home', 'main'] });
    f.api.fails.set('home', responder);

    assert.equal((await f.run()).reply, 'Answered on main');
    assert.deepEqual(loudErrors(f.logged), [], `own HTTP ${status}: not loud on 1st`);

    f.clock.now += LENDER_RETRY_MS + 1;
    assert.equal((await f.run()).reply, 'Answered on main');
    assert.deepEqual(loudErrors(f.logged), [], `own HTTP ${status}: not loud on 2nd`);

    f.clock.now += LENDER_RETRY_MS + 1;
    assert.equal((await f.run()).reply, 'Answered on main');
    const afterThird = loudErrors(f.logged);
    assert.equal(afterThird.length, 1, `own HTTP ${status}: expected 1 loud error on 3rd, got: ${JSON.stringify(f.logged)}`);
    assert.match(afterThird[0], new RegExp(`sidecar: ERROR:.*own.*home.*HTTP ${status}`));
    assert.doesNotMatch(afterThird[0], /sk-ant|\.sock/);
    assert.ok(!afterThird[0].includes(SECRET));

    f.clock.now += LENDER_RETRY_MS + 1;
    assert.equal((await f.run()).reply, 'Answered on main');
    assert.equal(loudErrors(f.logged).length, 1, `own HTTP ${status}: logged once, not repeated on 4th`);
  }
});

test('a success on a route resets its consecutive 401/403 refusal count', async t => {
  const f = await setup(t);
  const person = await f.conversation();
  f.api.fails.set('main', unauthorized);

  // Two refusals, then a success: count resets before reaching 3.
  assert.equal((await person.run()).reply, 'Answered on spare');
  f.clock.now += LENDER_RETRY_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(loudErrors(f.logged), []);

  f.api.fails.delete('main');
  f.clock.now += LENDER_RETRY_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on main');

  // Two more refusals (401 then 403): still below 3 because the success reset the streak.
  f.api.fails.set('main', unauthorized);
  assert.equal((await person.run()).reply, 'Answered on spare');
  f.clock.now += LENDER_RETRY_MS + 1;
  f.api.fails.set('main', forbidden);
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.deepEqual(loudErrors(f.logged), [], 'two refusals after a reset must not log loudly');

  // Third consecutive refusal after the reset triggers once, naming HTTP 403.
  f.clock.now += LENDER_RETRY_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on spare');
  assert.equal(loudErrors(f.logged).length, 1);
  assert.match(loudErrors(f.logged)[0], /sidecar: ERROR:.*borrowed.*main.*HTTP 403/);

  // Another success resets again, so a fresh streak of 3 logs loudly once more.
  f.api.fails.delete('main');
  f.clock.now += LENDER_RETRY_MS + 1;
  assert.equal((await person.run()).reply, 'Answered on main');

  f.api.fails.set('main', unauthorized);
  for (let i = 0; i < 3; i++) {
    assert.equal((await person.run()).reply, 'Answered on spare');
    f.clock.now += LENDER_RETRY_MS + 1;
  }
  assert.equal(loudErrors(f.logged).length, 2, 'fresh streak of 3 after reset logs once again');
  assert.match(loudErrors(f.logged)[1], /sidecar: ERROR:.*borrowed.*main.*HTTP 401/);
});

// Only Claude goes by route: any other provider's call is the models' own,
// untouched, and no route is looked up for it.
test('a model of another provider is called as it is, with no route looked up', async () => {
  const router = claudeRoutes.claudeRouter([{ name: 'primary', socketPath: '/tmp/fictional-own.sock' }], { secret: 's'.repeat(40), log: () => {} });
  const answer = { kind: 'the models\' own stream' }, called = [];
  let looked = false;
  const wrapped = router.wrap({ stream: (...args) => { called.push(args); return answer; }, streamSimple: () => answer },
    async () => { looked = true; return 'primary'; });
  const model = { provider: 'openai', api: 'openai-responses', id: 'gpt-fictional' };
  assert.equal(wrapped.stream(model, { messages: [] }, { sessionId: 'conv-1' }), answer);
  assert.deepEqual(called, [[model, { messages: [] }, { sessionId: 'conv-1' }]]);
  assert.equal(looked, false);
});
