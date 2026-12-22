import assert from 'node:assert/strict';
import { test } from 'node:test';
import { subscriptionSettings } from '../server.mjs';

// A subscription grant is sealed for a scope: SUBSCRIPTION_VAULT_SCOPE, else
// DEPLOYMENT_ENVIRONMENT. It is read only where a subscription file is set, and
// with neither it stops naming both, rather than reading the grant under a
// scope nobody chose.
const KEY = 'a'.repeat(64);
const settings = overrides => ({ vaultKey: KEY, application: 'install.example.test', ...overrides });
const NEITHER = /SUBSCRIPTION_VAULT_SCOPE.*DEPLOYMENT_ENVIRONMENT/;

test('a subscription file with neither scope set stops, naming both', () => {
  for (const blank of [{}, { scope: '', environment: '' }, { scope: '  ', environment: ' ' }]) {
    assert.throws(() => subscriptionSettings(settings({ claude: '/store/claude.json', ...blank })), NEITHER, JSON.stringify(blank));
    assert.throws(() => subscriptionSettings(settings({ chatgpt: '/store/chatgpt.json', ...blank })), NEITHER, JSON.stringify(blank));
  }
});

test('SUBSCRIPTION_VAULT_SCOPE seals the grants, else DEPLOYMENT_ENVIRONMENT, as given', () => {
  const both = subscriptionSettings(settings({ claude: '/store/claude.json', chatgpt: '/store/chatgpt.json', scope: 'pinned', environment: 'staging' }));
  assert.deepEqual(both.claudeSubscription, { file: '/store/claude.json', vaultKey: KEY, environment: 'pinned', application: 'install.example.test' });
  assert.deepEqual(both.chatgptSubscription, { file: '/store/chatgpt.json', vaultKey: KEY, environment: 'pinned', application: 'install.example.test' });

  const environment = subscriptionSettings(settings({ claude: '/store/claude.json', scope: ' ', environment: 'production' }));
  assert.equal(environment.claudeSubscription.environment, 'production');
  assert.equal(environment.chatgptSubscription, undefined);
});

test('with no subscription file, neither scope is needed', () => {
  assert.deepEqual(subscriptionSettings(settings({})), { claudeSubscription: undefined, chatgptSubscription: undefined });
  assert.deepEqual(subscriptionSettings({ claude: '', chatgpt: '' }), { claudeSubscription: undefined, chatgptSubscription: undefined });
});

test('an unnamed install seals for the default application', () => {
  const { claudeSubscription } = subscriptionSettings({ claude: '/store/claude.json', vaultKey: KEY, application: '', environment: 'production' });
  assert.equal(claudeSubscription.application, undefined);
});
