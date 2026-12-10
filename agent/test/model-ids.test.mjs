// A model id may itself hold a slash, as a gateway's do
// (`gateway/bedrock/claude-sonnet-5-5`): the provider is what comes before the
// first slash and the model is all the rest, as routeName writes it and the
// helper's choice reads it (subagent.mjs). Scripted model and a Rails stand-in only.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createModels } from '@earendil-works/pi-ai/models';
import { fauxProvider, fauxAssistantMessage as message } from '@earendil-works/pi-ai/providers/faux';
import { createRuntime } from '../runtime.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { privateDir } from './processes.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const route = { provider: 'gateway', modelId: 'bedrock/claude-sonnet-5-5' };

test('an agent on a model whose id holds a slash runs on that whole model', async t => {
  const cwd = await privateDir('omakase-model-ids-');
  const asked = [];
  const faux = fauxProvider({ provider: route.provider, models: [{ id: route.modelId, name: 'Claude Sonnet 5.5', reasoning: true }] });
  faux.setResponses([(_context, _options, _state, model) => { asked.push(model.id); return message('hello'); }]);
  const models = createModels();
  models.setProvider(faux.provider);
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { frameIntervalMs: 20 } }, {
    models, model: route, routes: [route], invoke: rails.invoke, authorize: async requested => ({ ...requested, allowed: true, cwd }) });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });

  const submission = await runtime.submit(id, { ...scope, requestId: 'go', content: 'hi',
    definition: definition({ model: 'gateway/bedrock/claude-sonnet-5-5' }) });
  await (await runtime.harness.submission(submission.id, ctx)).wait(ctx);

  assert.deepEqual(asked, ['bedrock/claude-sonnet-5-5']);
  assert.ok((await runtime.entries(id, scope)).entries.some(entry => entry.role === 'assistant' && entry.content === 'hello'));
});
