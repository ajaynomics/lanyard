// Every Claude route Rails names, as a default or on its allow-list, is one this sidecar's own catalogue runs.
// Rails' tests stub the sidecar's models, so a default the sidecar could not resolve passed there and would have
// failed every turn on it (Claude 5.6, 21 Dec). Nothing is stubbed here: Rails' files, read as they are, against
// productionModels.
import assert from 'node:assert/strict';
import test from 'node:test';
import { readFileSync } from 'node:fs';
import { ownCredentialModels, productionModels } from '../runtime.mjs';

const RAILS_FILES = ['config/pi_durable.yml', 'config/agents/assistant/agent.yml', 'app/models/agent.rb'];
const named = RAILS_FILES.flatMap(file => [...readFileSync(new URL(`../../${file}`, import.meta.url), 'utf8')
  .matchAll(/\b(anthropic(?:-api)?)\/(claude-[a-z0-9-]+)/g)].map(([route, provider, modelId]) => ({ file, route, provider, modelId })));

test('every Claude route Rails names resolves on the install\'s credential, and on a person\'s own plan or key', () => {
  const { models } = productionModels({ anthropicApiKey: 'synthetic-api-key' });
  const own = ownCredentialModels();
  assert.ok(named.length > 0);
  for (const { file, route, provider, modelId } of named) {
    assert.ok(models.getModel('anthropic', modelId), `${route} in ${file}`);
    assert.ok(own.getModel(provider, modelId), `${route} in ${file}, on their own`);
  }
});

test('Opus and Sonnet 5.6 resolve, priced and sized as Anthropic lists them', () => {
  const { models } = productionModels({ anthropicApiKey: 'synthetic-api-key' });
  const opus = models.getModel('anthropic', 'claude-opus-5-6');
  const sonnet = models.getModel('anthropic', 'claude-sonnet-5-6');
  assert.deepEqual([opus?.name, opus?.cost], ['Claude Opus 5.6', { input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5 }]);
  assert.deepEqual([sonnet?.name, sonnet?.cost], ['Claude Sonnet 5.6', { input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5 }]);
  for (const model of [opus, sonnet]) assert.deepEqual([model.contextWindow, model.maxTokens, model.provider], [1000000, 128000, 'anthropic']);
});
