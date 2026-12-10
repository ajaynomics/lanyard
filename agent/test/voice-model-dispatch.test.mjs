import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createServer as httpServer } from 'node:http';
import { join } from 'node:path';
import test from 'node:test';
import { WebSocketServer } from 'ws';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createModels, createProvider } from '@earendil-works/pi-ai/models';
import { anthropicProvider } from '@earendil-works/pi-ai/providers/anthropic';
import { anthropicMessagesApi } from '@earendil-works/pi-ai/api/anthropic-messages.lazy';
import { openaiCodexProvider } from '@earendil-works/pi-ai/providers/openai-codex';
import { openAICodexResponsesApi } from '@earendil-works/pi-ai/api/openai-codex-responses.lazy';
import { createServer } from '../server.mjs';
import { definition } from './rails-stand-in.mjs';
import { client, privateDir } from './processes.mjs';

const proof = { membershipId: '42', submissionId: '43', submissionDigest: 'a'.repeat(64) };
const marker = 'The app verified the human speaker for this turn as a current member of this workspace.';
const voice = 'Read the fixture calendar by phone';
const written = 'An ordinary written turn';
const answer = 'A synthetic provider answer';

function claudeAnswer(model, tool = false) {
  const usage = { input_tokens: 3, output_tokens: 1 };
  const block = tool ? { type: 'tool_use', id: 'toolu_fixture', name: 'clock', input: {} } : { type: 'text', text: '' };
  const delta = tool ? { type: 'input_json_delta', partial_json: '{}' } : { type: 'text_delta', text: answer };
  return [
    { type: 'message_start', message: { id: 'msg_fixture', model, type: 'message', role: 'assistant', content: [], stop_reason: null, usage } },
    { type: 'content_block_start', index: 0, content_block: block },
    { type: 'content_block_delta', index: 0, delta },
    { type: 'content_block_stop', index: 0 },
    { type: 'message_delta', delta: { stop_reason: tool ? 'tool_use' : 'end_turn' }, usage }, { type: 'message_stop' }
  ].map(event => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join('');
}

function codexAnswer() {
  const item = { type: 'message', id: 'msg_fixture', role: 'assistant', status: 'completed',
    content: [{ type: 'output_text', text: answer, annotations: [] }] };
  return [
    { type: 'response.created', response: { id: 'resp_fixture', status: 'in_progress' } },
    { type: 'response.output_item.added', output_index: 0, item: { ...item, status: 'in_progress', content: [] } },
    { type: 'response.output_text.delta', output_index: 0, content_index: 0, delta: answer },
    { type: 'response.output_item.done', output_index: 0, item },
    { type: 'response.completed', response: { id: 'resp_fixture', status: 'completed', output: [item],
      usage: { input_tokens: 3, output_tokens: 1, total_tokens: 4 } } }
  ];
}

for (const [kind, revoke] of [['Claude Messages', true], ['Claude Messages', false], ['Codex WebSocket', true], ['Codex WebSocket', false]])
test(`${kind}: a real resend is ${revoke ? 'blocked on removal' : 'counted separately'}; written turns stay out`, { timeout: 12_000 }, async t => {
  const codex = kind === 'Codex WebSocket';
  const provider = codex ? openaiCodexProvider() : anthropicProvider();
  const api = codex ? openAICodexResponsesApi() : anthropicMessagesApi();
  const modelId = codex ? 'gpt-6.2-sol' : 'claude-opus-5-5';
  const model = provider.getModels().find(each => each.id === modelId);
  const token = codex ? ['header', JSON.stringify({ 'https://api.openai.com/auth': { chatgpt_account_id: 'fixture-account' } }), 'signature']
    .map(part => Buffer.from(part).toString('base64url')).join('.') : 'fixture-claude-key';
  const attempts = [], checked = [], failures = [];
  let current = true;
  const receive = (body, type) => {
    const messages = codex ? body.input : body.messages;
    const user = JSON.stringify(messages.findLast(message => message.role === 'user'));
    assert.ok(user.includes(written) || user.includes(voice));
    const turn = user.includes(written) ? 'written' : 'voice';
    const first = !attempts.some(row => row.turn === turn);
    const trusted = codex ? messages.filter(message => message.role === 'developer' || message.role === 'system') : body.system;
    assert.ok(!user.includes(marker), 'the caller cannot author the verification');
    attempts.push({ turn, type, trusted: JSON.stringify(trusted)?.includes(marker) ?? false });
    if (revoke && turn === 'voice' && first) current = false;
    return first;
  };
  const wire = httpServer(async (req, res) => {
    try {
      assert.equal(req.method, 'POST');
      assert.equal(req.url.split('?')[0], '/v1/messages');
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      const body = JSON.parse(Buffer.concat(chunks));
      if (receive(body, 'http') && body.thread !== undefined) {
        assert.equal(body.thread?.type, 'create');
        return res.writeHead(400, { 'content-type': 'application/json' }).end(JSON.stringify({ type: 'error',
          error: { type: 'invalid_request_error', message: 'thread: Extra inputs are not permitted' } }));
      }
      assert.equal(body.thread, undefined);
      res.writeHead(200, { 'content-type': 'text/event-stream' }).end(claudeAnswer(modelId));
    } catch (err) { failures.push(err.message); res.writeHead(500).end(); }
  });
  const sockets = new WebSocketServer({ server: wire });
  sockets.on('connection', socket => socket.on('message', raw => {
    try {
      const body = JSON.parse(raw.toString());
      assert.equal(body.type, 'response.create');
      if (receive(body, 'websocket')) socket.send(JSON.stringify({ type: 'error', code: 'previous_response_not_found', message: 'Fixture continuation missing' }));
      else for (const event of codexAnswer()) socket.send(JSON.stringify(event));
    } catch (err) { failures.push(err.message); socket.close(); }
  }));
  wire.listen(0, '127.0.0.1');
  await once(wire, 'listening');
  t.after(() => { for (const socket of sockets.clients) socket.terminate(); sockets.close(); wire.closeAllConnections(); wire.close(); });
  const baseUrl = `http://127.0.0.1:${wire.address().port}`;
  const models = createModels();
  models.setProvider(createProvider({ id: provider.id, name: 'Loopback provider', baseUrl, api,
    auth: { apiKey: { name: 'Fixture', resolve: async () => ({ auth: { apiKey: token } }) } },
    models: [{ ...model, baseUrl, ...(codex ? {} : { compat: { ...model.compat, supportsMessageThreads: true } }) }] }));
  const cwd = await privateDir('voice-dispatch-');
  const config = { storePath: join(cwd, 'store.sqlite'), sidecarToken: 'synthetic-sidecar-token', limits: { maxRetries: 0 } };
  const app = await createServer(config, { models, model: { provider: provider.id, modelId }, authorize: async scope => {
    if (scope.voiceProof) checked.push({ proof: scope.voiceProof, current, speaker: scope.voiceSpeaker });
    return { ...scope, allowed: true, cwd, ...(scope.voiceProof ? { voiceVerified: current } : {}),
      ...(current && scope.voiceSpeaker ? { voiceSpeaker: { name: 'Fictional Dispatch Speaker', role: 'member' } } : {}) };
  }, invoke: async () => { assert.fail('no tools expected'); } });
  t.after(() => app.close());
  assert.ok(app.readiness().ready);
  const { port } = await app.listen(0);
  const request = client({ url: `http://127.0.0.1:${port}` }, config);
  const { body: { id } } = await request('/v1/conversations', { requestId: 'create' });
  const root = `/v1/conversations/${id}`;
  const def = definition({ model: `${provider.id}/${modelId}`, tools: [], capabilities: [] });
  const submit = async (route, content, more = {}) => {
    const { status, body } = await request(`${root}/${route}`, { requestId: route, whenBusy: 'reject', content, definition: def, ...more });
    assert.equal(status, 202);
    return { id: body.id, settled: await (await app.runtime.harness.submission(body.id, ctx)).wait(ctx) };
  };
  const phone = await submit('phone-chat-submissions', voice, { humanPrincipal: { channel: 'voice', ...proof } });
  assert.deepEqual(failures, []);
  const transport = codex ? 'websocket' : 'http';
  const voiceSends = revoke ? 1 : 2;
  assert.deepEqual(attempts, Array(voiceSends).fill({ turn: 'voice', type: transport, trusted: true }));
  assert.deepEqual(checked, [true, true, !revoke].map(current => ({ proof, current, speaker: true })));
  const status = revoke ? 'unanswered' : 'done';
  assert.equal(phone.settled.status, status);
  const poll = `${root}/phone-submissions/${phone.id}?actorId=alice&workspaceId=one`;
  const received = (await request(poll)).body;
  assert.equal(received.status, status);
  if (codex && revoke) {
    assert.deepEqual(received, { status });
  } else {
    assert.ok(received.diagnostics, 'the real guarded send must be observed in the private reply poll');
    const { submissionId, generations, replyGeneration } = received.diagnostics;
    assert.equal(submissionId, proof.submissionId);
    const [[generation, sends], ...other] = Object.entries(generations);
    assert.deepEqual(other, []);
    assert.match(generation, /^[1-9][0-9]*$/);
    assert.equal(replyGeneration, revoke ? undefined : generation);
    assert.deepEqual(Object.values(sends), codex ? [] : Array(voiceSends).fill(['present', 1]));
    for (const key of Object.keys(sends)) assert.match(key, /^[0-9a-f-]{36}$/);
    assert.equal(JSON.stringify(received.diagnostics).includes(marker), false);
    assert.equal(JSON.stringify(received.diagnostics).includes(voice), false);
    assert.deepEqual((await request(poll)).body, received, 'repeated polls must name the same sends');
  }
  assert.equal((await request(poll.replace('actorId=alice', 'actorId=mallory'))).status, 404);
  const typed = await submit('submissions', written);
  assert.equal(typed.settled.status, 'done');
  assert.equal((await request(poll.replace(`/phone-submissions/${phone.id}?`, `/phone-submissions/${typed.id}?`))).status, 404);
  assert.deepEqual(failures, []);
  assert.deepEqual(attempts.slice(voiceSends), Array(codex || revoke ? 2 : 1).fill({ turn: 'written', type: transport, trusted: false }));
  assert.equal(checked.length, 3, 'ordinary retries need no voice affirmation');
});

for (const mixed of [false, true])
test(mixed ? 'a real mixed run counts both placed inputs without a verified-speaker section' :
  'Claude continuation is unknown; its full resend belongs to the same generation, not the earlier reply', { timeout: 12_000 }, async t => {
  const wire = httpServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks));
    sends.push({ thread: body.thread?.type, hasSystem: Object.hasOwn(body, 'system') });
    if (body.thread?.type === 'continue') {
      res.writeHead(400, { 'content-type': 'application/json' }).end(JSON.stringify({ type: 'error',
        error: { type: 'invalid_request_error', message: 'Fixture thread missing', details: { error_code: 'thread_not_found' } } }));
    } else res.writeHead(200, { 'content-type': 'text/event-stream' }).end(claudeAnswer(modelId, mixed && sends.length === 1));
  });
  const sends = [], proofs = [];
  const invoked = Promise.withResolvers(), continueTool = Promise.withResolvers();
  wire.listen(0, '127.0.0.1');
  await once(wire, 'listening');
  t.after(() => { wire.closeAllConnections(); wire.close(); });
  const baseUrl = `http://127.0.0.1:${wire.address().port}`;
  const modelId = 'claude-opus-5-5';
  const model = anthropicProvider().getModels().find(each => each.id === modelId);
  const models = createModels();
  models.setProvider(createProvider({ id: 'anthropic', name: 'Loopback Claude', baseUrl, api: anthropicMessagesApi(),
    auth: { apiKey: { name: 'Fixture', resolve: async () => ({ auth: { apiKey: 'fixture-claude-key' } }) } },
    models: [{ ...model, baseUrl, compat: { ...model.compat, supportsMessageThreads: true } }] }));
  const cwd = await privateDir('voice-thread-');
  const config = { storePath: join(cwd, 'store.sqlite'), sidecarToken: 'synthetic-sidecar-token', limits: { maxRetries: 0 } };
  const app = await createServer(config, { models, model: { provider: 'anthropic', modelId }, authorize: async scope => {
    if (scope.voiceProof) proofs.push([scope.voiceProof.submissionId, scope.voiceSpeaker]);
    return { ...scope, allowed: true, cwd, ...(scope.voiceProof ? { voiceVerified: true } : {}),
      ...(scope.voiceSpeaker ? { voiceSpeaker: { name: 'Fictional Thread Speaker', role: 'member' } } : {}) };
  }, invoke: async call => {
    assert.equal(call.tool, 'clock');
    invoked.resolve();
    await continueTool.promise;
    return { status: 'done', result: 'Fictional time' };
  } });
  t.after(() => continueTool.resolve());
  t.after(() => app.close());
  assert.ok(app.readiness().ready);
  const { port } = await app.listen(0);
  const request = client({ url: `http://127.0.0.1:${port}` }, config);
  const { body: { id } } = await request('/v1/conversations', { requestId: 'create' });
  const root = `/v1/conversations/${id}`;
  const tools = mixed ? [{ name: 'clock', description: 'Read the fictional time', parameters: { type: 'object', properties: {} } }] : [];
  const def = definition({ model: `anthropic/${modelId}`, tools, capabilities: [] });
  const submit = async submissionId => {
    const { status, body } = await request(`${root}/phone-chat-submissions`, { requestId: submissionId,
      whenBusy: 'reject', content: `A fictional Voice question ${submissionId}`, definition: def,
      humanPrincipal: { channel: 'voice', ...proof, submissionId } });
    assert.equal(status, 202);
    return body.id;
  };
  const diagnostics = async id => {
    assert.equal((await (await app.runtime.harness.submission(id, ctx)).wait(ctx)).status, 'done');
    return (await request(`${root}/phone-submissions/${id}?actorId=alice&workspaceId=one`)).body.diagnostics;
  };
  const firstId = await submit('43');
  if (mixed) {
    await invoked.promise;
    const steer = await request(`${root}/submissions`, { requestId: 'steer', whenBusy: 'steer', content: written, definition: def });
    assert.equal(steer.body.status, 'queued');
    continueTool.resolve();
    const receipt = await diagnostics(firstId);
    assert.deepEqual(Object.values(receipt.generations).flatMap(Object.values), [['present', 1], ['absent', 2]]);
    assert.deepEqual(Object.values(receipt.generations[receipt.replyGeneration]), [['absent', 2]]);
    assert.deepEqual(proofs, [['43', true], ['43', true], ['43', undefined]]);
    assert.equal((await request(`${root}/phone-submissions/${steer.body.id}?actorId=alice&workspaceId=one`)).status, 404);
    return;
  }
  const first = await diagnostics(firstId);
  const second = await diagnostics(await submit('44'));
  assert.deepEqual(sends, [{ thread: 'create', hasSystem: true }, { thread: 'continue', hasSystem: false }, { thread: 'create', hasSystem: true }]);
  assert.deepEqual(proofs, [['43', true], ['43', true], ['44', true], ['44', true], ['44', true]]);
  assert.equal(first.submissionId, '43');
  assert.equal(second.submissionId, '44');
  assert.notEqual(first.replyGeneration, second.replyGeneration);
  assert.deepEqual(Object.values(first.generations[first.replyGeneration]), [['present', 1]]);
  assert.deepEqual(Object.values(second.generations[second.replyGeneration]), [['unknown', 1], ['present', 1]]);
});
