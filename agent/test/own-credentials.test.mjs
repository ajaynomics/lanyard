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
import { createRuntime, failureReason, ownCredentialModels } from '../runtime.mjs';
import { webSearchExtension } from '../web-search.mjs';
import { fauxAssistantMessage as message } from './scripted-provider.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { privateDir } from './processes.mjs';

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
async function turn(t, credential) {
  const cwd = await privateDir('omakase-own-credential-');
  const seen = [], asked = [];
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { frameIntervalMs: 20 } }, {
    models: fauxModels('anthropic', seen), ownModels: fauxModels('anthropic-api', seen), model: ROUTE, routes: [ROUTE],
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
  for (const credential of [{ kind: 'ai_gateway', key: OWN_KEY }, { kind: 'anthropic_key', key: '' }, { kind: 'chatgpt_sub', key: OWN_KEY }]) {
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
