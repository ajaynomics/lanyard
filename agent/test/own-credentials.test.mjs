// A workspace's own model sign-in or key (Rails' Credential), handed by Rails
// at each model request as `modelCredential`: the request then goes out on it,
// through models that hold none of the install's credentials, and never on the
// install's. Every key here is made up.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createModels } from '@earendil-works/pi-ai/models';
import { fauxProvider } from '@earendil-works/pi-ai/providers/faux';
import { createRuntime, failureReason, ownCredentialModels, summaryFallback } from '../runtime.mjs';
import { webSearchExtension } from '../web-search.mjs';
import { fauxAssistantMessage as message } from './scripted-provider.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { eventually, privateDir } from './processes.mjs';
import { createServer } from 'node:http';
import { publicAddress, gatewayProvider, GATEWAY_PROVIDER } from '../ai-gateway.mjs';

const OWN_KEY = 'sk-ant-api03-made-up-own-key-0123456789';
const INSTALL_KEY = 'sk-ant-oat01-made-up-install-sign-in-0123';
const ROUTE = { provider: 'anthropic', modelId: 'claude-opus-5-5' };

function fauxModels(provider, seen) {
  const faux = fauxProvider({ provider, models: [{ id: ROUTE.modelId, name: 'Claude Opus 5.5', reasoning: true }] });
  faux.setResponses([(_context, options) => { seen.push({ provider, apiKey: options?.apiKey }); return message('hello'); }]);
  const models = createModels({ credentials: { read: async () => ({ type: 'api_key', key: INSTALL_KEY }),
    modify: async () => { throw new Error('no'); }, delete: async () => { throw new Error('no'); }, list: async () => [] } });
  models.setProvider(faux.provider);
  return models;
}

// One turn of an agent on Claude, Rails answering each model request with `credential`.
async function turn(t, credential, { ownModels } = {}) {
  const cwd = await privateDir('omakase-own-credential-');
  const seen = [], asked = [];
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { frameIntervalMs: 20 } }, {
    models: fauxModels('anthropic', seen), ownModels: ownModels ?? fauxModels('anthropic-api', seen), model: ROUTE, routes: [ROUTE],
    invoke: rails.invoke, authorize: async requested => {
      asked.push(requested);
      return { ...requested, allowed: true, cwd, ...('gateway' in requested && credential ? { modelCredential: credential } : {}) };
    } });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sent = await runtime.submit(id, { ...scope, requestId: 'go', content: 'hi', definition: definition({ model: 'anthropic/claude-opus-5-5' }) });
  await (await runtime.harness.submission(sent.id, ctx)).wait(ctx);
  return { seen, asked, snapshot: await runtime.snapshot(id, scope) };
}

test('each model request names its model to Rails; with no credential of its own, it goes out on the install\'s as before', async t => {
  const { seen, asked, snapshot } = await turn(t, undefined);
  assert.ok(asked.some(requested => requested.gateway === false && requested.model === 'anthropic/claude-opus-5-5'), JSON.stringify(asked));
  assert.deepEqual(seen, [{ provider: 'anthropic', apiKey: undefined }], 'the install\'s models, on their own credential');
  assert.ok(!snapshot.failure, JSON.stringify(snapshot.failure));
});

test('with a key of its own, the request goes out on that key, through models that hold no install credential', async t => {
  const { seen, snapshot } = await turn(t, { kind: 'anthropic_key', key: OWN_KEY });
  assert.deepEqual(seen, [{ provider: 'anthropic-api', apiKey: OWN_KEY }], 'never the install\'s models or key');
  assert.ok(!snapshot.failure, JSON.stringify(snapshot.failure));
});

test('a credential of its own the sidecar can\'t use stops the turn, saying so, and never falls back to the install\'s', async t => {
  for (const credential of [{ kind: 'ai_gateway', key: OWN_KEY }, { kind: 'anthropic_key', key: '' }, { kind: 'chatgpt_sub', key: OWN_KEY },
    { kind: 'gateway', key: OWN_KEY }, { kind: 'gateway', key: OWN_KEY, baseUrl: 'ftp://gateway.example.test' }]) {
    const { seen, snapshot } = await turn(t, credential);
    assert.deepEqual(seen, [], JSON.stringify(credential));
    assert.equal(snapshot.failure?.reason, 'own_credential_unusable', JSON.stringify(credential));
  }
  assert.equal(failureReason({ reason: 'model_error', detail: 'own_credential_unusable' }), 'own_credential_unusable');
});

test('the models for own credentials never reach the install\'s: without a key handed in, a request is not configured', async () => {
  const own = ownCredentialModels();
  for (const provider of ['anthropic', 'anthropic-api', 'openai', 'openai-codex']) {
    assert.ok(own.getModels(provider).length > 0, provider);
    assert.equal(await own.getAuth(provider), undefined, `${provider} has no credential of its own`);
  }
});

// A gateway of the workspace's own on this machine: it answers `answer` and
// keeps every request, so the test sees exactly what left the sidecar.
async function ownGateway(t, answer) {
  const requests = [];
  const server = createServer((request, response) => {
    let body = '';
    request.on('data', chunk => { body += chunk; });
    request.on('end', () => { requests.push({ method: request.method, path: request.url, headers: request.headers, body }); answer(request, response, body); });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => server.close(resolve)));
  return { requests, url: `http://127.0.0.1:${server.address().port}` };
}

function streamed(_request, response) {
  const usage = { input_tokens: 3, output_tokens: 1 };
  const sse = events => events.map(([event, data]) => `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`).join('');
  response.writeHead(200, { 'content-type': 'text/event-stream' });
  response.end(sse([
    ['message_start', { type: 'message_start', message: { id: 'msg_1', type: 'message', role: 'assistant', model: 'm', content: [], stop_reason: null, usage } }],
    ['content_block_start', { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }],
    ['content_block_delta', { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'hello' } }],
    ['content_block_stop', { type: 'content_block_stop', index: 0 }],
    ['message_delta', { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage }],
    ['message_stop', { type: 'message_stop' }]
  ]));
}

test('with a gateway of its own, the turn goes to {base}/v1/messages with that key in the gateway\'s header, never the install\'s', async t => {
  const gateway = await ownGateway(t, streamed);
  const { seen, snapshot } = await turn(t, { kind: 'gateway', key: OWN_KEY, baseUrl: gateway.url }, { ownModels: ownCredentialModels({ gatewayAddress: () => true }) });
  assert.deepEqual(seen, [], 'never the install\'s models');
  assert.ok(!snapshot.failure, JSON.stringify(snapshot.failure));
  assert.deepEqual(gateway.requests.map(request => `${request.method} ${request.path}`), ['POST /v1/messages']);
  const [{ headers, body }] = gateway.requests;
  assert.equal(headers.apikey, OWN_KEY);
  for (const name of ['x-api-key', 'authorization']) assert.ok(!String(headers[name] ?? '').includes(OWN_KEY), `not in ${name}`);
  assert.ok(!JSON.stringify(headers).includes(INSTALL_KEY));
  assert.equal(JSON.parse(body).model, 'bedrock/claude-opus-5-5', 'the gateway\'s route for the agent\'s Claude model');
});

test('the install\'s GATEWAY_HEADER names the header for a workspace\'s gateway too', async t => {
  const gateway = await ownGateway(t, streamed);
  const { snapshot } = await turn(t, { kind: 'gateway', key: OWN_KEY, baseUrl: gateway.url }, { ownModels: ownCredentialModels({ gatewayHeader: 'x-gateway-key', gatewayAddress: () => true }) });
  assert.ok(!snapshot.failure, JSON.stringify(snapshot.failure));
  assert.equal(gateway.requests[0].headers['x-gateway-key'], OWN_KEY);
  assert.equal(gateway.requests[0].headers.apikey, undefined);
});

test('a workspace gateway with a path prefix, /v1 or /v1/messages sends POST {prefix}/v1/messages', async t => {
  for (const [suffix, expectedPath] of [
    ['/anthropic', '/anthropic/v1/messages'],
    ['/team/claude/v1', '/team/claude/v1/messages'],
    ['/team/claude/v1/', '/team/claude/v1/messages'],
    ['/team/claude/v1/messages', '/team/claude/v1/messages'],
    ['/v1/messages', '/v1/messages']
  ]) {
    const gateway = await ownGateway(t, streamed);
    const { seen, snapshot } = await turn(t, { kind: 'gateway', key: OWN_KEY, baseUrl: `${gateway.url}${suffix}` },
      { ownModels: ownCredentialModels({ gatewayAddress: () => true }) });
    assert.deepEqual(seen, [], 'never the install\'s models');
    assert.ok(!snapshot.failure, `${suffix}: ${JSON.stringify(snapshot.failure)}`);
    assert.deepEqual(gateway.requests.map(request => `${request.method} ${request.path}`), [`POST ${expectedPath}`], suffix);
    assert.equal(gateway.requests[0].headers.apikey, OWN_KEY, suffix);
    assert.equal(gateway.requests[0].headers['x-api-key'], undefined, suffix);
  }
});

test('a workspace gateway with a fetched model route sends that model id to {base}/v1/messages', async t => {
  const gateway = await ownGateway(t, streamed);
  const { seen, snapshot } = await turn(t, { kind: 'gateway', key: OWN_KEY, baseUrl: gateway.url, model: 'custom/claude-opus-4-6' },
    { ownModels: ownCredentialModels({ gatewayAddress: () => true }) });
  assert.deepEqual(seen, [], 'never the install\'s models');
  assert.ok(!snapshot.failure, JSON.stringify(snapshot.failure));
  assert.deepEqual(gateway.requests.map(request => `${request.method} ${request.path}`), ['POST /v1/messages']);
  assert.equal(JSON.parse(gateway.requests[0].body).model, 'custom/claude-opus-4-6');
  assert.equal(gateway.requests[0].headers.apikey, OWN_KEY);
});

test('an own-gateway/<id> model routes through the workspace gateway and refuses without a gateway credential', async t => {
  const gateway = await ownGateway(t, streamed);
  const cwd = await privateDir('omakase-own-gateway-route-');
  const seen = [], asked = [];
  const rails = railsStandIn();
  let handed = { kind: 'gateway', key: OWN_KEY, baseUrl: gateway.url, model: 'custom/claude-opus-4-6' };
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { frameIntervalMs: 20 } }, {
    models: fauxModels('anthropic', seen), ownModels: ownCredentialModels({ gatewayAddress: () => true }), model: ROUTE, routes: [ROUTE],
    invoke: rails.invoke, authorize: async requested => {
      asked.push(requested);
      return { ...requested, allowed: true, cwd, ...('gateway' in requested && handed ? { modelCredential: handed } : {}) };
    } });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sent = await runtime.submit(id, { ...scope, requestId: 'go', content: 'hi', definition: definition({ model: 'own-gateway/custom/claude-opus-4-6' }) });
  await (await runtime.harness.submission(sent.id, ctx)).wait(ctx);
  const snapshot = await runtime.snapshot(id, scope);
  assert.deepEqual(seen, [], 'never the install\'s models');
  assert.ok(!snapshot.failure, JSON.stringify(snapshot.failure));
  assert.ok(asked.some(requested => requested.gateway === false && requested.model === 'own-gateway/custom/claude-opus-4-6'), JSON.stringify(asked));
  assert.equal(JSON.parse(gateway.requests[0].body).model, 'custom/claude-opus-4-6');

  // A new agent's fixed route (Rails' AiGateway.starting_model): Rails hands no model beside the address and key.
  handed = { kind: 'gateway', key: OWN_KEY, baseUrl: gateway.url };
  const fixed = await runtime.submit(id, { ...scope, requestId: 'fixed', content: 'hi there', definition: definition({ model: 'own-gateway/bedrock/claude-opus-5-5' }) });
  await (await runtime.harness.submission(fixed.id, ctx)).wait(ctx);
  assert.ok(!(await runtime.snapshot(id, scope)).failure);
  assert.deepEqual(seen, [], 'never the install\'s models');
  assert.equal(JSON.parse(gateway.requests.at(-1).body).model, 'bedrock/claude-opus-5-5');
  assert.equal(gateway.requests.at(-1).headers.apikey, OWN_KEY);

  handed = undefined;
  const refused = await runtime.submit(id, { ...scope, requestId: 'go2', content: 'hi again', definition: definition({ model: 'own-gateway/custom/claude-opus-4-6' }) });
  await (await runtime.harness.submission(refused.id, ctx)).wait(ctx);
  assert.equal((await runtime.snapshot(id, scope)).failure?.reason, 'own_credential_unusable');

  handed = { kind: 'claude_sub', key: OWN_KEY };
  const wrongKind = await runtime.submit(id, { ...scope, requestId: 'go3', content: 'wrong kind', definition: definition({ model: 'own-gateway/claude-opus-5-5' }) });
  await (await runtime.harness.submission(wrongKind.id, ctx)).wait(ctx);
  assert.equal((await runtime.snapshot(id, scope)).failure?.reason, 'own_credential_unusable');

  await assert.rejects(
    () => runtime.submit(id, { ...scope, requestId: 'go4', content: 'bad id', definition: definition({ model: 'own-gateway/bad model' }) }),
    error => error.status === 422 && error.category === 'model_unavailable'
  );
  assert.equal(summaryFallback({ provider: 'own-gateway', modelId: 'custom/claude-opus-4-6' }, [ROUTE], () => ({ contextWindow: 200000 })), undefined);
});

for (const [what, answer] of [
  ['redirects', (request, response) => { response.writeHead(302, { location: '/login' }); response.end(); }],
  ['answers with a web page', (_request, response) => { response.writeHead(200, { 'content-type': 'text/html' }); response.end('<html>Sign in</html>'); }]
]) {
  test(`a gateway of its own that ${what} fails the turn loud, follows nothing and never falls back`, async t => {
    const gateway = await ownGateway(t, answer);
    const { seen, snapshot } = await turn(t, { kind: 'gateway', key: OWN_KEY, baseUrl: gateway.url }, { ownModels: ownCredentialModels({ gatewayAddress: () => true }) });
    assert.deepEqual(seen, []);
    assert.deepEqual(gateway.requests.map(request => request.path), ['/v1/messages'], 'the redirect is not followed');
    // As the install's gateway's does (ai-gateway.mjs): a failed turn, not a reply.
    assert.equal(snapshot.failure?.reason, 'model_error', JSON.stringify(snapshot.failure));
  });
}

// The provider turns down the agent's own key (HTTP 401 or 403): its owner learns to fix it on its Models page.
// An install route's 401 stays credential_missing (claude-routes.test.mjs, 'every route HTTP ${status}').
test('a gateway of its own that turns its key down (401 or 403) stops the turn as own_credential_rejected; another error does not', async t => {
  for (const [status, reason] of [[401, 'own_credential_rejected'], [403, 'own_credential_rejected'], [400, 'model_error']]) {
    const gateway = await ownGateway(t, (_request, response) => {
      response.writeHead(status, { 'content-type': 'application/json' });
      response.end(JSON.stringify({ type: 'error', error: { type: 'authentication_error', message: 'denied' } }));
    });
    const { seen, snapshot } = await turn(t, { kind: 'gateway', key: OWN_KEY, baseUrl: gateway.url }, { ownModels: ownCredentialModels({ gatewayAddress: () => true }) });
    assert.deepEqual(seen, [], 'never the install\'s');
    assert.equal(snapshot.failure?.reason, reason, `HTTP ${status}`);
  }
  assert.equal(failureReason({ reason: 'model_error', detail: 'own_credential_rejected' }), 'own_credential_rejected');
});

test('when an own-gateway fails later (expired key 401 or server down 503), nothing falls back to the install key and retrying succeeds once it recovers', async t => {
  let mode = '401';
  const gateway = await ownGateway(t, (request, response) => {
    if (mode === '401') {
      response.writeHead(401, { 'content-type': 'application/json' });
      response.end(JSON.stringify({ type: 'error', error: { type: 'authentication_error', message: 'expired' } }));
    } else if (mode === '503') {
      response.writeHead(503, { 'content-type': 'application/json' });
      response.end(JSON.stringify({ type: 'error', error: { type: 'overloaded_error', message: 'down' } }));
    } else {
      streamed(request, response);
    }
  });
  const cwd = await privateDir('omakase-own-gateway-recover-');
  const seen = [];
  const rails = railsStandIn();
  const handed = { kind: 'gateway', key: OWN_KEY, baseUrl: gateway.url };
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { frameIntervalMs: 20 } }, {
    models: fauxModels('anthropic', seen), ownModels: ownCredentialModels({ gatewayAddress: () => true }), model: ROUTE, routes: [ROUTE],
    invoke: rails.invoke, authorize: async requested => ({ ...requested, allowed: true, cwd, ...('gateway' in requested ? { modelCredential: handed } : {}) }) });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const def = definition({ model: 'own-gateway/bedrock/claude-opus-5-5' });

  const first = await runtime.submit(id, { ...scope, requestId: 'expired', content: 'hi', definition: def });
  await (await runtime.harness.submission(first.id, ctx)).wait(ctx);
  assert.equal((await runtime.snapshot(id, scope)).failure?.reason, 'own_credential_rejected');
  assert.deepEqual(seen, [], 'never falls back to install key on 401');

  mode = '503';
  const second = await runtime.submit(id, { ...scope, requestId: 'down', content: 'hi again', definition: def });
  await (await runtime.harness.submission(second.id, ctx)).wait(ctx);
  assert.equal((await runtime.snapshot(id, scope)).failure?.reason, 'model_error');
  assert.deepEqual(seen, [], 'never falls back to install key on 503');

  mode = 'ok';
  const third = await runtime.submit(id, { ...scope, requestId: 'recovered', content: 'try again', definition: def });
  const done = await (await runtime.harness.submission(third.id, ctx)).wait(ctx);
  assert.equal(done.status, 'done');
  assert.equal((await runtime.snapshot(id, scope)).failure, null);
  assert.deepEqual(seen, [], 'still never touches install key');
  assert.equal(gateway.requests.at(-1).headers.apikey, OWN_KEY);
});

test('web_search on an own-gateway office says plainly it is turned off because of the office gateway, with no model or internal names', async () => {
  const api = { conversationId: 'conv-gw', agent: async () => ({ model: { provider: 'own-gateway', modelId: 'bedrock/claude-opus-5-5' } }) };
  let fetched = false;
  const search = webSearchExtension({
    credential: async () => ({ key: INSTALL_KEY }),
    reserve: async () => ({ allowed: true }),
    fetch: async () => { fetched = true; throw new Error('must not fetch'); },
    timeoutMs: 5000,
  }).tools.find(each => each.name === 'web_search');

  const result = await search.execute({ query: 'weather' }, api, {});
  assert.equal(result.isError, true);
  assert.equal(fetched, false);
  const text = result.output[0].text;
  assert.equal(text, 'Web search is turned off because this office uses its own AI gateway.');
  assert.ok(!/model|own-gateway|bedrock/i.test(text), text);
});

test('a strict gateway refusing mid-convo effort and mid-convo tool_addition with 400 still completes a full conversation: messages, a tool call, a tool change, and a summary', async t => {
  const sse = events => events.map(([event, data]) => `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`).join('');
  let callCount = 0;
  const gateway = await ownGateway(t, (_request, response, rawBody) => {
    const body = JSON.parse(rawBody);
    const hasMidConvoEffort = (body.messages ?? []).some(msg => msg && typeof msg === 'object' && 'output_config' in msg);
    const hasToolAddition = (body.messages ?? []).some(msg =>
      Array.isArray(msg?.content) && msg.content.some(block => block?.type === 'tool_addition' || block?.type === 'tool_removal'));
    if (hasMidConvoEffort || hasToolAddition) {
      response.writeHead(400, { 'content-type': 'application/json' });
      response.end(JSON.stringify({ type: 'error', error: { type: 'invalid_request_error', message: 'Extra inputs are not permitted' } }));
      return;
    }
    callCount += 1;
    const usage = { input_tokens: 10, output_tokens: 5 };
    const wantTool = callCount === 2;
    const events = wantTool ? [
      ['message_start', { type: 'message_start', message: { id: `msg_${callCount}`, type: 'message', role: 'assistant', model: body.model, content: [], stop_reason: null, usage } }],
      ['content_block_start', { type: 'content_block_start', index: 0, content_block: { type: 'tool_use', id: 'toolu_gw_1', name: 'note', input: {} } }],
      ['content_block_delta', { type: 'content_block_delta', index: 0, delta: { type: 'input_json_delta', partial_json: JSON.stringify({ key: 'saved' }) } }],
      ['content_block_stop', { type: 'content_block_stop', index: 0 }],
      ['message_delta', { type: 'message_delta', delta: { stop_reason: 'tool_use' }, usage }],
      ['message_stop', { type: 'message_stop' }]
    ] : [
      ['message_start', { type: 'message_start', message: { id: `msg_${callCount}`, type: 'message', role: 'assistant', model: body.model, content: [], stop_reason: null, usage } }],
      ['content_block_start', { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }],
      ['content_block_delta', { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: `Reply ${callCount}` } }],
      ['content_block_stop', { type: 'content_block_stop', index: 0 }],
      ['message_delta', { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage }],
      ['message_stop', { type: 'message_stop' }]
    ];
    response.writeHead(200, { 'content-type': 'text/event-stream' });
    response.end(sse(events));
  });

  const cwd = await privateDir('omakase-own-gateway-strict-convo-');
  const seen = [];
  const rails = railsStandIn();
  const handed = { kind: 'gateway', key: OWN_KEY, baseUrl: gateway.url };
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { frameIntervalMs: 20 }, compaction: { keepRecentTokens: 1 } }, {
    models: fauxModels('anthropic', seen), ownModels: ownCredentialModels({ gatewayAddress: () => true }), model: ROUTE, routes: [ROUTE],
    invoke: rails.invoke, authorize: async requested => ({ ...requested, allowed: true, cwd, ...('gateway' in requested ? { modelCredential: handed } : {}) }) });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const initialTools = [{ name: 'note', description: 'Save a note', parameters: { type: 'object', additionalProperties: false, properties: { key: { type: 'string' } }, required: ['key'] } }];
  const expandedTools = [...initialTools, { name: 'lookup', description: 'Look up a fact', parameters: { type: 'object', additionalProperties: false, properties: { q: { type: 'string' } }, required: ['q'] } }];

  // Turn 1: ordinary message.
  const t1 = await runtime.submit(id, { ...scope, requestId: 't1', content: 'Hello', definition: definition({ model: 'own-gateway/bedrock/claude-opus-5-5', tools: initialTools, capabilities: [] }) });
  assert.equal((await (await runtime.harness.submission(t1.id, ctx)).wait(ctx)).status, 'done');

  // Turn 2: triggers tool call + tool result.
  const t2 = await runtime.submit(id, { ...scope, requestId: 't2', content: 'Save a note', definition: definition({ model: 'own-gateway/bedrock/claude-opus-5-5', tools: initialTools, capabilities: [] }) });
  assert.equal((await (await runtime.harness.submission(t2.id, ctx)).wait(ctx)).status, 'done');
  assert.ok(rails.calls.some(c => c.tool === 'note'), 'tool call ran');

  // Turn 3: mid-conversation tool change (adds `lookup` tool).
  const t3 = await runtime.submit(id, { ...scope, requestId: 't3', content: 'Now with another tool', definition: definition({ model: 'own-gateway/bedrock/claude-opus-5-5', tools: expandedTools, capabilities: [] }) });
  assert.equal((await (await runtime.harness.submission(t3.id, ctx)).wait(ctx)).status, 'done');

  // Summary / compaction over the strict gateway.
  await runtime.compact(id, { ...scope, requestId: 'c1' });
  await eventually(async () => (await runtime.entries(id, scope)).entries.some(entry => entry.role === 'summary'));
  await eventually(async () => (await runtime.snapshot(id, scope)).compaction === null);

  assert.equal((await runtime.snapshot(id, scope)).failure, null);
  assert.deepEqual(seen, [], 'zero requests to install models');
  assert.ok(gateway.requests.length >= 5, `expected turns + tool follow-up + summary, got ${gateway.requests.length}`);
  for (const req of gateway.requests) {
    assert.equal(req.headers.apikey, OWN_KEY);
    const parsed = JSON.parse(req.body);
    assert.ok(!(parsed.messages ?? []).some(msg => msg && typeof msg === 'object' && 'output_config' in msg), 'never mid-convo effort');
  }
});

// Server-side request forgery: a workspace's gateway may name any host, so the
// address it resolves to is checked at connect, and the request goes to that
// checked address (no second lookup a rebinding name could answer differently).
test('a gateway of its own whose name resolves to this machine is refused at connect, and nothing reaches it', async t => {
  const gateway = await ownGateway(t, streamed);
  const { port } = new URL(gateway.url);
  const { seen, snapshot } = await turn(t, { kind: 'gateway', key: OWN_KEY, baseUrl: `http://localhost:${port}` }, { ownModels: ownCredentialModels() });
  assert.deepEqual(gateway.requests, [], 'no request reached it');
  assert.deepEqual(seen, [], 'nor the install\'s');
  assert.equal(snapshot.failure?.reason, 'model_error', JSON.stringify(snapshot.failure));
});

for (const host of ['127.0.0.1', '0x7f.0.0.1']) {
  test(`a gateway of its own at an address written in its URL, ${host}, is refused, and nothing reaches it`, async t => {
    const gateway = await ownGateway(t, streamed);
    const { port } = new URL(gateway.url);
    const { seen, snapshot } = await turn(t, { kind: 'gateway', key: OWN_KEY, baseUrl: `http://${host}:${port}` }, { ownModels: ownCredentialModels() });
    assert.deepEqual(gateway.requests, [], 'an address in the URL connects with no lookup, so it is checked before');
    assert.deepEqual(seen, []);
    assert.equal(snapshot.failure?.reason, 'model_error', JSON.stringify(snapshot.failure));
  });
}

// One request to a workspace's gateway at `baseUrl`, with its address check
// (`guard`: the lookup and what counts as public), as ownGateway sends it.
// No retries, so each lookup is the one connection's.
function askOwnGateway(baseUrl, guard) {
  const none = async () => undefined, refuse = async () => { throw new Error('no'); };
  const models = createModels({ credentials: { read: none, modify: refuse, delete: refuse, list: async () => [] },
    authContext: { env: none, fileExists: async () => false } });
  models.setProvider(gatewayProvider(undefined, { guard }));
  const model = { ...models.getModel(GATEWAY_PROVIDER, 'bedrock/claude-opus-5-5'), baseUrl };
  return models.completeSimple(model, { systemPrompt: 'x', messages: [{ role: 'user', content: 'Hello', timestamp: 1 }] },
    { apiKey: OWN_KEY, maxRetries: 0 });
}

// The name is `localhost`, the only one this suite's transport lets through
// (local-only.mjs); the stub decides what it resolves to.
test('a name that resolves to a public address and a private one is refused, and nothing reaches it', async t => {
  const gateway = await ownGateway(t, streamed);
  const { port } = new URL(gateway.url);
  const lookup = (_name, _options, callback) => callback(null, [{ address: '93.184.216.34', family: 4 }, { address: '127.0.0.1', family: 4 }]);
  const reply = await askOwnGateway(`http://localhost:${port}`, { lookup });
  assert.equal(reply.stopReason, 'error');
  assert.deepEqual(gateway.requests, [], 'every address must be public, not some');
});

test('a name that answers public and then private (rebinding) is looked up once, and its socket never reaches the private one', async t => {
  const gateway = await ownGateway(t, streamed);
  const { port } = new URL(gateway.url);
  let calls = 0;
  // 127.0.0.2 stands in for a public address: nothing listens there, so the connection fails at once, off the network.
  const lookup = (_name, _options, callback) => callback(null, [{ address: calls++ === 0 ? '127.0.0.2' : '127.0.0.1', family: 4 }]);
  const reply = await askOwnGateway(`http://localhost:${port}`, { lookup, allowed: address => address === '127.0.0.2' });
  assert.equal(reply.stopReason, 'error');
  assert.deepEqual(gateway.requests, [], 'the socket goes to the checked address');
  assert.equal(calls, 1, 'no second lookup a rebinding name could answer differently');
});

test('only a public address is one a workspace\'s gateway may reach', () => {
  for (const address of ['127.0.0.1', '127.8.9.1', '10.0.0.9', '172.16.0.1', '172.31.255.255', '192.168.1.1', '169.254.169.254', '100.64.0.1',
    '100.127.255.254', '0.0.0.0', '::1', '::', 'fe80::1', 'fc00::1', 'fd12:3456::1', '::ffff:127.0.0.1', '::ffff:169.254.169.254',
    '::ffff:7f00:1', '::ffff:a00:9', '::ffff:0:0', 'not an address',
    // IETF protocol assignments, benchmarking, multicast, reserved and broadcast; IPv6 multicast,
    // NAT64 and 6to4 (each can carry a private IPv4 address), and the IPv4-compatible form of loopback.
    '192.0.0.1', '198.18.0.1', '198.19.255.255', '224.0.0.1', '239.255.255.250', '240.0.0.1', '255.255.255.255',
    'ff02::1', '64:ff9b::7f00:1', '2002:7f00:1::', '::7f00:1'])
    assert.equal(publicAddress(address), false, address);
  for (const address of ['93.184.216.34', '8.8.8.8', '100.128.0.1', '172.32.0.1', '198.20.0.1', '223.255.255.254', '2606:4700::1111',
    '2003::1', '::ffff:93.184.216.34'])
    assert.equal(publicAddress(address), true, address);
});

test('web search refuses a gateway of the agent\'s own and sends its key nowhere', async t => {
  const passThrough = globalThis.fetch;
  t.after(() => { globalThis.fetch = passThrough; });
  const sent = [];
  globalThis.fetch = async (...args) => { sent.push(args); throw new Error('no request'); };
  const extension = webSearchExtension({ credential: async () => ({ key: INSTALL_KEY }), timeoutMs: 5000,
    reserve: async () => ({ modelCredential: { kind: 'gateway', key: OWN_KEY, baseUrl: 'https://gateway.example.test' } }) });
  const tool = extension.tools.find(each => each.name === 'web_search');
  const result = await tool.execute({ query: 'weather' }, { conversationId: 1, agent: async () => ({ model: ROUTE }) }, {});
  assert.equal(result.isError, true);
  assert.deepEqual(sent, []);
});

test('web search goes out on the agent\'s own key, never the install\'s', async t => {
  const passThrough = globalThis.fetch;
  t.after(() => { globalThis.fetch = passThrough; });
  const sent = [];
  globalThis.fetch = async (_input, init = {}) => {
    sent.push(new Headers(init.headers));
    return new Response('event: message_stop\ndata: {"type":"message_stop"}\n\n', { headers: { 'content-type': 'text/event-stream' } });
  };
  const extension = webSearchExtension({ credential: async () => ({ key: INSTALL_KEY }), timeoutMs: 5000,
    reserve: async () => ({ modelCredential: { kind: 'anthropic_key', key: OWN_KEY } }) });
  const tool = extension.tools.find(each => each.name === 'web_search');
  await tool.execute({ query: 'weather' }, { conversationId: 1, agent: async () => ({ model: ROUTE }) }, {});
  assert.equal(sent.length, 1);
  assert.equal(sent[0].get('x-api-key'), OWN_KEY);
  assert.equal(sent[0].get('authorization'), null, 'not the install\'s sign-in');
});

test('web search logs permission reserve and provider failures whole', async t => {
  const errors = [];
  t.mock.method(console, 'error', line => errors.push(String(line)));
  const api = { conversationId: 1, agent: async () => ({ model: ROUTE }) };

  const denied = webSearchExtension({
    credential: async () => ({ key: INSTALL_KEY }),
    reserve: async () => { throw Object.assign(new Error(`reserve_fail_${INSTALL_KEY}`), { status: 503 }); },
    timeoutMs: 5000,
  }).tools.find(each => each.name === 'web_search');
  assert.equal((await denied.execute({ query: 'weather' }, api, {})).isError, true);
  assert.ok(errors.includes(`web-search: permission reserve failed: Error: reserve_fail_${INSTALL_KEY} (HTTP 503)`), errors.join('\n'));

  errors.length = 0;
  const timed = webSearchExtension({
    credential: async () => ({ key: INSTALL_KEY }),
    reserve: async () => ({}),
    fetch: (_url, init) => new Promise((_, reject) => {
      init.signal.addEventListener('abort', () => reject(init.signal.reason ?? new Error('aborted')), { once: true });
    }),
    timeoutMs: 15,
  }).tools.find(each => each.name === 'web_search');
  assert.equal((await timed.execute({ query: 'weather' }, api, {})).isError, true);
  assert.ok(errors.some(line => /web-search: provider search timed out/.test(line)), errors.join('\n'));

  errors.length = 0;
  const lenderDown = webSearchExtension({
    credential: async () => ({ key: INSTALL_KEY }),
    reserve: async () => ({}),
    fetch: async () => { throw Object.assign(new Error(`lender_${OWN_KEY}`), { code: 'lender_unreachable' }); },
    timeoutMs: 5000,
  }).tools.find(each => each.name === 'web_search');
  assert.equal((await lenderDown.execute({ query: 'weather' }, api, {})).isError, true);
  assert.ok(errors.some(line => /web-search: credential lender unreachable/.test(line)), errors.join('\n'));

  errors.length = 0;
  const netFail = webSearchExtension({
    credential: async () => ({ key: INSTALL_KEY }),
    reserve: async () => ({}),
    fetch: async () => { throw Object.assign(new TypeError(`net_${OWN_KEY}`), { code: 'ECONNRESET' }); },
    timeoutMs: 5000,
  }).tools.find(each => each.name === 'web_search');
  assert.equal((await netFail.execute({ query: 'weather' }, api, {})).isError, true);
  assert.ok(errors.includes(`web-search: provider search failed: TypeError: net_${OWN_KEY} (ECONNRESET)`), errors.join('\n'));
});

// Anthropic's Messages endpoint, stood in for at the fetch pi-ai sends through:
// it records each body and answers every one with a short streamed reply, each
// under a new message id, as a thread's replies are.
function anthropicMessagesStandIn(t) {
  const passThrough = globalThis.fetch;
  const bodies = [];
  bodies.headers = [];
  const sse = events => events.map(([event, data]) => `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`).join('');
  globalThis.fetch = async (input, init = {}) => {
    const url = new URL(typeof input === 'string' || input instanceof URL ? input : input.url);
    if (url.hostname === '127.0.0.1') return passThrough(input, init);
    if (!url.href.startsWith('https://api.anthropic.com/v1/messages')) throw new Error(`unexpected request to ${url.href}`);
    const body = JSON.parse(init.body);
    bodies.push(body);
    bodies.headers.push(new Headers(init.headers));
    const usage = { input_tokens: 5, output_tokens: 1 };
    return new Response(sse([
      ['message_start', { type: 'message_start', message: { id: `msg_${bodies.length}`, type: 'message', role: 'assistant', model: body.model, content: [], stop_reason: null, usage } }],
      ['content_block_start', { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }],
      ['content_block_delta', { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: `Noted ${bodies.length}` } }],
      ['content_block_stop', { type: 'content_block_stop', index: 0 }],
      ['message_delta', { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage }],
      ['message_stop', { type: 'message_stop' }]
    ]), { headers: { 'content-type': 'text/event-stream' } });
  };
  t.after(() => { globalThis.fetch = passThrough; });
  return bodies;
}

test('an agent on its own Claude sign-in: three turns of one conversation, each answered, and every continuation carries the billing block alone', async t => {
  const bodies = anthropicMessagesStandIn(t);
  const cwd = await privateDir('own-claude-session-');
  const rails = railsStandIn();
  const credential = { kind: 'claude_sub', key: `sk-ant-oat01-${'x'.repeat(48)}` };
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { frameIntervalMs: 20 } }, {
    models: fauxModels('anthropic', []), ownModels: ownCredentialModels(), model: ROUTE, routes: [ROUTE], invoke: rails.invoke,
    authorize: async requested => ({ ...requested, allowed: true, cwd, ...('gateway' in requested ? { modelCredential: credential } : {}) }) });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const said = ['Remember that my dentist is on Tuesday', 'And my haircut is on Friday', 'What is on Tuesday?'];
  for (const [index, content] of said.entries()) {
    const sent = await runtime.submit(id, { ...scope, requestId: `turn-${index}`, content, definition: definition({ model: 'anthropic/claude-opus-5-5' }) });
    const done = await (await runtime.harness.submission(sent.id, ctx)).wait(ctx);
    assert.equal(done.status, 'done', `turn ${index + 1}`);
    assert.ok(Number.isInteger(done.answer), `turn ${index + 1} is answered`);
    assert.equal((await runtime.snapshot(id, scope)).failure, null, `turn ${index + 1}`);
  }

  assert.equal(bodies.length, 3);
  for (const headers of bodies.headers) assert.equal(headers.get('authorization'), `Bearer ${credential.key}`);
  assert.deepEqual(bodies.map(body => body.thread?.type), ['create', 'continue', 'continue']);
  const [created, ...continued] = bodies;
  const billing = created.system.filter(block => block.text?.includes('cc_version='));
  assert.equal(billing.length, 1, 'the first turn carries the billing block once');
  for (const body of continued) assert.deepEqual(body.system, [{ type: 'text', text: billing[0].text }]);
});
