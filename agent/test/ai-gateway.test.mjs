// The install's AI gateway (ai-gateway.mjs): its settings, its models, the
// request it sends, and the line Rails holds at every model request
// (AiGateway): each says whether it goes to the gateway, and a refusal stops
// the run, said why, before anything is sent. Every key and address here is
// made up; the gateway is stood in for inside the process.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { readFileSync } from 'node:fs';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { gatewaySettings, gatewayProvider, GATEWAY_PROVIDER, GATEWAY_MODELS } from '../ai-gateway.mjs';
import { productionModels, failureReason, cacheRetention, createRuntime, READINESS_REASONS, summaryFallback } from '../runtime.mjs';
import { scriptedProvider, fauxAssistantMessage as message } from './scripted-provider.mjs';
import { createModels } from '@earendil-works/pi-ai/models';
import { fauxProvider } from '@earendil-works/pi-ai/providers/faux';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { obj } from '@earendil-works/pi-schema';
import { defineExtension, defineTool } from '@earendil-works/pi-durable';
import { fauxToolCall as call } from './scripted-provider.mjs';
import { createServer } from 'node:http';

const URL_ = 'https://gateway.example.test/v1/';
const KEY = 'made-up-gateway-key-0123';

// One list of the gateway's routes for Rails and the sidecar: Rails offers a
// workspace's own gateway only for the Claude models it serves (Credential.kinds_for).
test('its routes are config/gateway-models.json, the list Rails reads', () => {
  const shared = JSON.parse(readFileSync(new URL('../../config/gateway-models.json', import.meta.url), 'utf8'));
  assert.deepEqual(GATEWAY_MODELS, shared);
  assert.ok(Object.isFrozen(GATEWAY_MODELS));
});

test('both settings or neither: one alone, or a bad one, stops the boot', () => {
  assert.equal(gatewaySettings(undefined, undefined), null);
  assert.equal(gatewaySettings('', ' '), null);
  assert.deepEqual(gatewaySettings(URL_, KEY), { baseUrl: 'https://gateway.example.test', key: KEY });
  assert.deepEqual(gatewaySettings('https://gateway.example.test/v1/messages/', KEY), { baseUrl: 'https://gateway.example.test', key: KEY });
  assert.deepEqual(gatewaySettings('https://gateway.example.test/anthropic/', KEY), { baseUrl: 'https://gateway.example.test/anthropic', key: KEY });
  assert.deepEqual(gatewaySettings('https://gateway.example.test/team/claude/v1', KEY), { baseUrl: 'https://gateway.example.test/team/claude', key: KEY });
  assert.deepEqual(gatewaySettings('https://gateway.example.test/team/claude/v1/messages/', KEY), { baseUrl: 'https://gateway.example.test/team/claude', key: KEY });
  for (const [url, key] of [[URL_, ''], ['', KEY], ['ftp://gateway.example.test', KEY], ['https://u:p@gateway.example.test', KEY],
    ['https://gateway.example.test?k=1', KEY], ['https://gateway.example.test/team/../other', KEY],
    ['https://gateway.example.test//anthropic', KEY], ['https://gateway.example.test/team/%2e%2e/other', KEY],
    ['https://gateway.example.test/team\\other', KEY], [URL_, 'short'], [URL_, 'has space in it'],
    // The key never goes over plain http to another host.
    ['http://gateway.example.test', KEY], ['http://gateway.example.test/anthropic', KEY], ['http://10.0.0.9:8000', KEY], ['http://gateway.internal', KEY]])
    assert.throws(() => gatewaySettings(url, key), /gateway_settings_incomplete/, `${url} ${key}`);
  for (const local of ['http://localhost:8000', 'http://127.0.0.1:8000', 'http://[::1]:8000', 'http://gateway:8000'])
    assert.equal(gatewaySettings(local, KEY).baseUrl, local, `${local}: this machine, or a container beside it`);
  assert.throws(() => productionModels({ gatewayUrl: URL_ }), /gateway_settings_incomplete/);
  assert.ok(READINESS_REASONS.includes('gateway_settings_incomplete'));
});

test('its models are the catalogue\'s Claude, under its own provider; one the catalogue lacks is not offered', () => {
  const { routes, models } = productionModels({ gatewayUrl: URL_, gatewayKey: KEY });
  assert.deepEqual(routes.filter(route => route.provider === GATEWAY_PROVIDER).map(route => route.modelId), Object.keys(GATEWAY_MODELS));
  const sonnet = models.getModel(GATEWAY_PROVIDER, 'bedrock/claude-sonnet-5-5');
  const others = productionModels({ anthropicApiKey: 'sk-ant-api03-made-up-for-tests-9876' });
  const catalogue = others.models.getModel('anthropic', 'claude-sonnet-5-5');
  assert.deepEqual([sonnet.contextWindow, sonnet.cost], [catalogue.contextWindow, catalogue.cost], 'usage and the ceiling count it at the catalogue\'s prices');
  assert.equal(others.routes.some(route => route.provider === GATEWAY_PROVIDER), false, 'unset, none');

  const partial = gatewayProvider('https://gateway.example.test', { catalogue: [catalogue] });
  assert.deepEqual(partial.getModels().map(model => model.id), ['bedrock/claude-sonnet-5-5']);
  assert.equal(cacheRetention(sonnet, {}), 'short');
  assert.equal(cacheRetention(catalogue, {}), 'long');
});

test('a request goes to the gateway\'s address with its one key in `apikey`, never to Anthropic', async t => {
  const sent = [];
  const passThrough = globalThis.fetch;
  t.after(() => { globalThis.fetch = passThrough; });
  globalThis.fetch = async (input, init = {}) => {
    const url = new URL(typeof input === 'string' || input instanceof URL ? input : input.url);
    sent.push({ url: url.href, headers: new Headers(init.headers ?? input.headers), body: JSON.parse(init.body ?? '{}') });
    const usage = { input_tokens: 3, output_tokens: 1 };
    const sse = events => events.map(([event, data]) => `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`).join('');
    return new Response(sse([
      ['message_start', { type: 'message_start', message: { id: 'msg_1', type: 'message', role: 'assistant', model: 'bedrock/claude-sonnet-5-5', content: [], stop_reason: null, usage } }],
      ['content_block_start', { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }],
      ['content_block_delta', { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Hello' } }],
      ['content_block_stop', { type: 'content_block_stop', index: 0 }],
      ['message_delta', { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage }],
      ['message_stop', { type: 'message_stop' }]
    ]), { headers: { 'content-type': 'text/event-stream' } });
  };
  const { models } = productionModels({ gatewayUrl: URL_, gatewayKey: KEY });
  const reply = await models.completeSimple(models.getModel(GATEWAY_PROVIDER, 'bedrock/claude-sonnet-5-5'),
    { systemPrompt: 'You are an assistant.', messages: [{ role: 'user', content: 'Hello', timestamp: 1 }] });
  assert.equal(reply.stopReason, 'stop', reply.errorMessage);
  assert.equal(reply.provider, GATEWAY_PROVIDER);
  assert.equal(sent.length, 1);
  assert.equal(new URL(sent[0].url).origin + new URL(sent[0].url).pathname, 'https://gateway.example.test/v1/messages');
  assert.equal(sent[0].headers.get('apikey'), KEY);
  assert.equal(sent[0].body.model, 'bedrock/claude-sonnet-5-5');
});

// A real HTTP gateway on this machine: it answers `answer` and keeps every
// request it was sent, so the test sees exactly what left the sidecar.
async function gatewayStandIn(t, answer) {
  const requests = [];
  const server = createServer((request, response) => {
    let body = '';
    request.on('data', chunk => { body += chunk; });
    request.on('end', () => { requests.push({ method: request.method, path: request.url, headers: request.headers, body }); answer(request, response); });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => server.close(resolve)));
  return { requests, url: `http://127.0.0.1:${server.address().port}/v1` };
}

const SIGN_IN = 'The AI gateway asked for a browser sign-in.';
const ask = models => models.completeSimple(models.getModel(GATEWAY_PROVIDER, 'bedrock/claude-sonnet-5-5'),
  { systemPrompt: 'You are an assistant.', messages: [{ role: 'user', content: 'Hello', timestamp: 1 }] });

// The gateway's streamed answer, as Anthropic's Messages API sends it.
function streamed(_request, response) {
  const usage = { input_tokens: 3, output_tokens: 1 };
  const sse = events => events.map(([event, data]) => `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`).join('');
  response.writeHead(200, { 'content-type': 'text/event-stream' });
  response.end(sse([
    ['message_start', { type: 'message_start', message: { id: 'msg_1', type: 'message', role: 'assistant', model: 'bedrock/claude-sonnet-5-5', content: [], stop_reason: null, usage } }],
    ['content_block_start', { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }],
    ['content_block_delta', { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Hello' } }],
    ['content_block_stop', { type: 'content_block_stop', index: 0 }],
    ['message_delta', { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage }],
    ['message_stop', { type: 'message_stop' }]
  ]));
}

test('over HTTP, one request to {base}/v1/messages, the key only in `apikey`, the model its route without `gateway/`', async t => {
  const gateway = await gatewayStandIn(t, streamed);
  const reply = await ask(productionModels({ gatewayUrl: gateway.url, gatewayKey: 'test-key' }).models);
  assert.equal(reply.stopReason, 'stop', reply.errorMessage);
  assert.deepEqual(gateway.requests.map(request => `${request.method} ${request.path}`), ['POST /v1/messages'], 'once, with no doubled /v1');
  const [{ headers, body }] = gateway.requests;
  assert.equal(headers.apikey, 'test-key');
  for (const name of ['x-api-key', 'authorization'])
    assert.ok(!String(headers[name] ?? '').includes('test-key'), `the key is not in ${name}`);
  assert.equal(JSON.parse(body).model, 'bedrock/claude-sonnet-5-5');
});

test('GATEWAY_HEADER names another header for the key', async t => {
  const gateway = await gatewayStandIn(t, streamed);
  const reply = await ask(productionModels({ gatewayUrl: gateway.url, gatewayKey: 'test-key', gatewayHeader: 'x-gateway-key' }).models);
  assert.equal(reply.stopReason, 'stop', reply.errorMessage);
  const [{ headers }] = gateway.requests;
  assert.equal(headers['x-gateway-key'], 'test-key');
  assert.equal(headers.apikey, undefined);
});

test('a gateway that redirects to a sign-in page fails the turn, saying so, and the page is never asked for', async t => {
  const gateway = await gatewayStandIn(t, (request, response) => {
    if (request.url === '/login') { response.writeHead(200, { 'content-type': 'text/html' }); response.end('<html>Sign in</html>'); return; }
    response.writeHead(302, { location: '/login' });
    response.end();
  });
  const reply = await ask(productionModels({ gatewayUrl: gateway.url, gatewayKey: 'test-key' }).models);
  assert.equal(reply.stopReason, 'error');
  assert.equal(reply.errorMessage, SIGN_IN);
  assert.equal(gateway.requests.some(request => request.path === '/login'), false, 'the redirect is not followed');
});

test('a gateway that answers with a web page fails the turn the same way', async t => {
  const gateway = await gatewayStandIn(t, (_request, response) => {
    response.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
    response.end('<html>Sign in</html>');
  });
  const reply = await ask(productionModels({ gatewayUrl: gateway.url, gatewayKey: 'test-key' }).models);
  assert.equal(reply.stopReason, 'error');
  assert.equal(reply.errorMessage, SIGN_IN);
});

// As Rails answers (Sidecar::AccessesController, AiGateway): this agent is in a
// client workspace, or its workspace was taken off the list.
async function run(t, refuse) {
  const cwd = await privateDir('omakase-gateway-');
  const asked = [];
  const provider = scriptedProvider([message('never')]);
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite') }, { ...provider,
    authorize: async requested => {
      asked.push(requested);
      const refused = 'gateway' in requested ? refuse(requested.gateway) : undefined;
      return refused ? { allowed: false, refused } : { ...requested, allowed: true, cwd };
    },
    invoke: async () => ({ status: 'done', result: {} }) });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sent = await runtime.submit(id, { ...scope, requestId: 'go', content: 'go' });
  await (await runtime.harness.submission(sent.id, ctx)).wait(ctx);
  return { asked, provider, snapshot: await runtime.snapshot(id, scope) };
}

test('each model request tells Rails whether it goes to the gateway; another provider\'s, refused for a client workspace, is never sent', async t => {
  const { asked, provider, snapshot } = await run(t, gateway => gateway ? undefined : 'gateway_only');
  assert.ok(asked.some(requested => requested.gateway === false), 'the scripted model is not the gateway\'s');
  assert.equal(provider.faux.state.callCount, 0, 'nothing reached the model');
  assert.equal(snapshot.failure?.reason, 'gateway_only');
});

test('allowed, the request runs as before', async t => {
  const { provider, snapshot } = await run(t, () => undefined);
  assert.equal(provider.faux.state.callCount, 1);
  assert.ok(!snapshot.failure, JSON.stringify(snapshot.failure));
});

test('the refusals are their own reasons, for the thread to say', () => {
  for (const reason of ['gateway_only', 'gateway_not_allowed'])
    assert.equal(failureReason({ reason: 'model_error', detail: reason }), reason);
});

test('a refused summary\'s fallback never crosses the line: a gateway model\'s stays on the gateway, or there is none', () => {
  const routes = [{ provider: 'anthropic', modelId: 'cheap' }, { provider: GATEWAY_PROVIDER, modelId: 'bedrock/big' },
    { provider: GATEWAY_PROVIDER, modelId: 'bedrock/small' }, { provider: 'anthropic', modelId: 'big' }];
  const models = { cheap: [200, 0.1], 'bedrock/big': [200, 5], 'bedrock/small': [200, 1], big: [200, 5] };
  const modelOf = route => ({ contextWindow: models[route.modelId][0], cost: { input: models[route.modelId][1] } });
  assert.deepEqual(summaryFallback(routes[1], routes, modelOf), routes[2]);
  assert.equal(summaryFallback(routes[2], routes.slice(0, 1).concat(routes[2]), modelOf), undefined, 'no other gateway model: none, not the cheaper Claude route');
  assert.deepEqual(summaryFallback(routes[3], routes, modelOf), routes[0]);
  assert.equal(summaryFallback(routes[0], [routes[0], routes[1]], modelOf), undefined, 'nor from another provider to the gateway');
  assert.equal(summaryFallback(routes[1], routes, modelOf, 'anthropic/cheap'), undefined, 'not even when named');
});

// A real gateway agent: its definition names `gateway/bedrock/…`, so the whole
// path (configureAs, the model's id, the access check) is the one it runs on.
async function gatewayAgent(t, allowed) {
  const cwd = await privateDir('omakase-gateway-agent-');
  const route = { provider: GATEWAY_PROVIDER, modelId: 'bedrock/claude-sonnet-5-5' };
  const reached = [], asked = [];
  const faux = fauxProvider({ provider: route.provider, models: [{ id: route.modelId, name: 'Claude Sonnet 5.5', reasoning: true }] });
  faux.setResponses([(_context, _options, _state, model) => { reached.push(model.id); return message('hello'); }]);
  const models = createModels();
  models.setProvider(faux.provider);
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { frameIntervalMs: 20 } }, {
    models, model: route, routes: [route], invoke: rails.invoke, authorize: async requested => {
      asked.push(requested);
      return 'gateway' in requested && !allowed ? { allowed: false, refused: 'gateway_not_allowed' } : { ...requested, allowed: true, cwd };
    } });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const submission = await runtime.submit(id, { ...scope, requestId: 'go', content: 'hi', definition: definition({ model: 'gateway/bedrock/claude-sonnet-5-5' }) });
  await (await runtime.harness.submission(submission.id, ctx)).wait(ctx);
  return { reached, asked, snapshot: await runtime.snapshot(id, scope) };
}

test('a gateway agent asks Rails with gateway: true, and allowed, its turn reaches the gateway\'s model', async t => {
  const { reached, asked, snapshot } = await gatewayAgent(t, true);
  assert.ok(asked.some(requested => requested.gateway === true));
  assert.equal(asked.some(requested => requested.gateway === false), false);
  assert.deepEqual(reached, ['bedrock/claude-sonnet-5-5']);
  assert.ok(!snapshot.failure, JSON.stringify(snapshot.failure));
});

test('a gateway agent whose workspace is not listed is refused before its turn is sent, saying why', async t => {
  const { reached, snapshot } = await gatewayAgent(t, false);
  assert.deepEqual(reached, []);
  assert.equal(snapshot.failure?.reason, 'gateway_not_allowed');
});

test('every check Rails is asked says what it is: a model request its side of the line, anything else `tool`', async t => {
  const cwd = await privateDir('omakase-gateway-tags-');
  const asked = [];
  const tools = defineExtension({ name: 'fixture.tag', tools: [defineTool({ name: 'fx_one', description: 'fx_one', parameters: obj({}), replay: 'safe',
    execute: async () => ({ output: [{ type: 'text', text: 'ok' }] }) })] });
  const provider = scriptedProvider([message(call('fx_one', {}), { stopReason: 'toolUse' }), message('done')]);
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite') }, { ...provider,
    authorize: async requested => { asked.push(requested); return { ...requested, allowed: true, cwd }; },
    invoke: async () => ({ status: 'done', result: {} }), extensions: [tools] });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sent = await runtime.submit(id, { ...scope, requestId: 'go', content: 'go' });
  await (await runtime.harness.submission(sent.id, ctx)).wait(ctx);

  assert.equal(provider.faux.state.callCount, 2);
  assert.ok(asked.length >= 4, JSON.stringify(asked));
  assert.equal(asked.filter(requested => 'gateway' in requested).length, 2, 'each model request');
  assert.ok(asked.filter(requested => !('gateway' in requested)).every(requested => requested.tool === true), JSON.stringify(asked));
  assert.ok(asked.every(requested => !('gateway' in requested && 'tool' in requested)), 'never both');
});
