// Antigravity comes only through Google's own `agy` CLI, run as a tool on a
// dedicated machine user (the hand_to_antigravity tool): never as a model
// provider, a subscription or an OAuth client here.
import assert from 'node:assert/strict';
import test from 'node:test';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { productionModels } from '../runtime.mjs';
import { createServer } from '../server.mjs';
import { privateDir } from './processes.mjs';

const root = join(import.meta.dirname, '..');
const VAULT_KEY = '7'.repeat(64);

test('no provider is Antigravity, even with a subscriptions file', async () => {
  const file = join(await privateDir('no-antigravity-models'), 'subscriptions.json');
  const { models, routes, subscriptions } = productionModels({ chatgptSubscription: { file, vaultKey: VAULT_KEY, environment: 'test' } });
  assert.equal(models.getProviders().some(provider => /antigravity|agy/i.test(provider.id)), false);
  assert.equal(routes.some(route => /antigravity|agy/i.test(route.provider)), false);
  assert.equal(Object.keys(subscriptions).some(name => /antigravity|agy/i.test(name)), false);
});

test('the sidecar has no Antigravity subscription route', async t => {
  const cwd = await privateDir('no-antigravity-route');
  const custody = { file: join(cwd, 'subscriptions.json'), vaultKey: VAULT_KEY, environment: 'test' };
  const server = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: 's'.repeat(32), railsToken: 'r'.repeat(32),
    claudeSubscription: custody, chatgptSubscription: custody },
  { authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: async () => ({ status: 'done', result: {} }) });
  t.after(() => server.close());
  const { port } = await server.listen(0);
  const headers = { authorization: `Bearer ${'s'.repeat(32)}`, 'content-type': 'application/json' };
  for (const path of ['antigravity', 'antigravity/start', 'antigravity/finish', 'antigravity/disconnect']) {
    const response = await fetch(`http://127.0.0.1:${port}/v1/subscriptions/${path}`,
      path === 'antigravity' ? { headers } : { method: 'POST', headers, body: JSON.stringify({ version: 0 }) });
    assert.equal(response.status, 404, path);
  }
  const listed = await (await fetch(`http://127.0.0.1:${port}/v1/models`, { headers })).json();
  assert.equal(JSON.stringify(listed).toLowerCase().includes('antigravity'), false);
});

test('no sidecar file loads the old Antigravity port or its package', () => {
  const files = [];
  const walk = dir => {
    for (const name of readdirSync(dir)) {
      if (name === 'node_modules' || name === 'test') continue;
      const path = join(dir, name);
      if (statSync(path).isDirectory()) walk(path);
      else if (name.endsWith('.mjs')) files.push(path);
    }
  };
  walk(root);
  const importing = files.filter(path => /from\s+['"][^'"]*antigravity[^'"]*['"]/.test(readFileSync(path, 'utf8')));
  assert.deepEqual(importing, []);
  const pkg = JSON.parse(readFileSync(join(root, 'package.json'), 'utf8'));
  assert.equal(Object.keys({ ...pkg.dependencies, ...pkg.devDependencies }).includes('pi-antigravity'), false);
});
