import test from 'node:test';
import assert from 'node:assert/strict';
import { productionModels } from '../runtime.mjs';
import { wrapKongModels, cleanKongBaseUrl, KONG_PROVIDER } from '../kong.mjs';

function sseResponse(text = 'pong') {
  const events = [
    `event: message_start\ndata: ${JSON.stringify({ type: 'message_start', message: { id: 'msg_1', type: 'message', role: 'assistant', model: 'bedrock/claude-sonnet-5-5', content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 10, output_tokens: 1 } } })}\n\n`,
    `event: content_block_start\ndata: ${JSON.stringify({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } })}\n\n`,
    `event: content_block_delta\ndata: ${JSON.stringify({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text } })}\n\n`,
    `event: content_block_stop\ndata: ${JSON.stringify({ type: 'content_block_stop', index: 0 })}\n\n`,
    `event: message_delta\ndata: ${JSON.stringify({ type: 'message_delta', delta: { stop_reason: 'end_turn', stop_sequence: null }, usage: { output_tokens: 5 } })}\n\n`,
    `event: message_stop\ndata: ${JSON.stringify({ type: 'message_stop' })}\n\n`
  ].join('');
  return new Response(events, { status: 200, headers: { 'content-type': 'text/event-stream' } });
}

test('cleanKongBaseUrl strips trailing slashes and /v1 suffix', () => {
  assert.equal(cleanKongBaseUrl('https://gw.example.com/bedrock/v1/'), 'https://gw.example.com/bedrock');
  assert.equal(cleanKongBaseUrl('  https://gw.example.com/v1  '), 'https://gw.example.com');
});

test('wrapKongModels routes to workspace Kong URL and virtual key even with no install key', async () => {
  const { models } = productionModels({ kongWorkspaceCredentials: true });
  const calls = [];
  const fakeFetch = async (url, init) => {
    const headers = Object.fromEntries(new Headers(init.headers).entries());
    calls.push({ url: String(url), headers });
    return sseResponse('workspace-ok');
  };
  const wrapped = wrapKongModels(
    models,
    async sessionId => ({ actorId: '1', workspaceId: sessionId === 's-a' ? '10' : '20' }),
    async ({ workspaceId }) => ({
      configured: true,
      baseUrl: `https://tenant-${workspaceId}.kong.example.com/bedrock/v1/`,
      apiKey: `vk-tenant-${workspaceId}`
    }),
    {}
  );

  const model = models.getModel(KONG_PROVIDER, 'bedrock/claude-sonnet-5-5');
  const result = await wrapped.completeSimple(model, { messages: [{ role: 'user', content: 'hi', timestamp: Date.now() }] }, { sessionId: 's-a', fetch: fakeFetch });
  assert.equal(result.stopReason, 'stop');
  assert.equal(calls.length, 1);
  assert.match(calls[0].url, /^https:\/\/tenant-10\.kong\.example\.com\/bedrock\/v1\/messages/);
  assert.equal(calls[0].headers['apikey'], 'vk-tenant-10');
});

test('wrapKongModels falls back to install Kong credentials when workspace has none', async () => {
  const { models } = productionModels({ kongApiKey: 'vk-install', kongBaseUrl: 'https://install.kong.example.com/bedrock' });
  const calls = [];
  const fakeFetch = async (url, init) => {
    const headers = Object.fromEntries(new Headers(init.headers).entries());
    calls.push({ url: String(url), headers });
    return sseResponse('install-ok');
  };
  const wrapped = wrapKongModels(
    models,
    async () => ({ actorId: '1', workspaceId: '10' }),
    async () => ({ configured: false }),
    { apiKey: 'vk-install', baseUrl: 'https://install.kong.example.com/bedrock' }
  );

  const model = models.getModel(KONG_PROVIDER, 'bedrock/claude-sonnet-5-5');
  const result = await wrapped.completeSimple(model, { messages: [{ role: 'user', content: 'hi', timestamp: Date.now() }] }, { sessionId: 's-fallback', fetch: fakeFetch });
  assert.equal(result.stopReason, 'stop');
  assert.equal(calls.length, 1);
  assert.match(calls[0].url, /^https:\/\/install\.kong\.example\.com\/bedrock\/v1\/messages/);
  assert.equal(calls[0].headers['apikey'], 'vk-install');
});

test('wrapKongModels fails closed when lookup fails and never falls back to install key', async () => {
  const { models } = productionModels({ kongApiKey: 'vk-install', kongBaseUrl: 'https://install.kong.example.com/bedrock' });
  let fetched = false;
  const fakeFetch = async () => { fetched = true; return sseResponse(); };
  const wrapped = wrapKongModels(
    models,
    async () => ({ actorId: '1', workspaceId: '10' }),
    async () => { throw new Error('rails_callback_failed'); },
    { apiKey: 'vk-install', baseUrl: 'https://install.kong.example.com/bedrock' }
  );

  const model = models.getModel(KONG_PROVIDER, 'bedrock/claude-sonnet-5-5');
  const result = await wrapped.completeSimple(model, { messages: [{ role: 'user', content: 'hi', timestamp: Date.now() }] }, { sessionId: 's-err', fetch: fakeFetch });
  assert.equal(result.stopReason, 'error');
  assert.match(result.errorMessage, /rails_callback_failed/);
  assert.equal(fetched, false);
});

test('wrapKongModels fails cleanly when neither workspace nor install has Kong credentials', async () => {
  const { models } = productionModels({ kongWorkspaceCredentials: true });
  let fetched = false;
  const fakeFetch = async () => { fetched = true; return sseResponse(); };
  const wrapped = wrapKongModels(
    models,
    async () => ({ actorId: '1', workspaceId: '10' }),
    async () => ({ configured: false }),
    {}
  );

  const model = models.getModel(KONG_PROVIDER, 'bedrock/claude-sonnet-5-5');
  const result = await wrapped.completeSimple(model, { messages: [{ role: 'user', content: 'hi', timestamp: Date.now() }] }, { sessionId: 's-none', fetch: fakeFetch });
  assert.equal(result.stopReason, 'error');
  assert.match(result.errorMessage, /kong_credentials_missing/);
  assert.equal(fetched, false);
});
