import assert from 'node:assert/strict';
import test from 'node:test';
import { browserRelay, CONTRACT } from '../browser-relay.mjs';
import { ApiKeyCredentials } from '../claude-api-key.mjs';
import { webFetchExtension } from '../web-fetch.mjs';

const CANARY_TOKEN = 'synthetic-canary-marker';
const canaryError = (path, props = {}, Klass = Error) =>
  Object.assign(new Klass(`https://auth.example.test/${path}?token=${CANARY_TOKEN}`), props);

// Each failure is logged with its error whole, message and all.
const assertLogged = (lines, pattern, label) => {
  assert.ok(lines.some(line => pattern.test(line)), `expected ${label} matching ${pattern}, got: ${JSON.stringify(lines)}`);
};

test('webFetchExtension logs credential lookup failures whole and falls back to HTTP', async () => {
  const logs = [];
  const urls = [];
  const ext = webFetchExtension({
    credential: async () => { throw canaryError('cred', { code: 'ECONNRESET' }, TypeError); },
    reserve: async () => { throw new Error('reserve_must_not_run'); },
    lookup: async () => [{ address: '93.184.216.34', family: 4 }],
    fetch: async url => {
      urls.push(String(url));
      return new Response('fallback body', { status: 200, headers: { 'content-type': 'text/plain' } });
    },
    log: line => logs.push(String(line)),
  });
  const tool = ext.tools[0];
  const res = await tool.execute(
    { url: 'https://example.test/page' },
    { conversationId: 1, agent: async () => ({ model: { provider: 'google-ai-ultra', modelId: 'gemini-4-neon' } }) },
    {},
  );
  assert.deepEqual(urls, ['https://example.test/page']);
  assert.ok(res.output[0].text.includes('fallback body'));
  assertLogged(logs, /^sidecar: web_fetch credential lookup failed: TypeError: https:\/\/auth\.example\.test\/cred\?token=synthetic-canary-marker \(ECONNRESET\)$/, 'webFetch.credential');
});

test('ApiKeyCredentials logs custody storage failures whole and still throws CUSTODY', async () => {
  const logs = [];
  const custody = new ApiKeyCredentials({
    storage: {
      transaction: async () => { throw canaryError('vault', { code: 'ECONNRESET' }, TypeError); },
    },
    vaultKey: 'a'.repeat(64),
    scope: { application: 'durable-assistants', environment: 'test', principal: 'durable-assistants', provider: 'anthropic-api' },
    log: line => logs.push(String(line)),
  });
  await assert.rejects(() => custody.key(), { message: 'API key custody unavailable; no fallback' });
  assertLogged(logs, /^claude-api-key: custody operation failed \(TypeError: .*\)$/, 'claudeApiKey.custody');
});

test('browserRelay fill logs sign-in redemption failures whole', async () => {
  const logs = [];
  const relayTarget = { host: 'relay.example.test', port: 2222, user: 'relay', computerUser: 'agent', keyring: 'agent-7' };
  const run = async (_target, script) => {
    if (script === '/opt/agent/ready.mjs') {
      return { code: 0, output: JSON.stringify({ contract: CONTRACT, user: 'browser', uid: 1001, devtools: { held: true } }) };
    }
    if (script === '/opt/agent/visit.mjs') {
      return { code: 0, output: JSON.stringify({ title: 'Login', text: 'Sign in', screenshot: 'jpeg' }) };
    }
    throw new Error(`unexpected script ${script}`);
  };
  const relay = browserRelay(async () => relayTarget, { run, log: line => logs.push(String(line)) });
  await relay.visit.execute({ url: 'https://example.test/login' }, { conversationId: 1 }, {});
  const res = await relay.fill(
    async () => { throw canaryError('sign-in', { status: 503 }); },
    { actorId: 'a1', workspaceId: 'w1', conversationId: '1', taskId: 't1', callId: 'c1' },
    { screenCheck: 'exact-origin-v1', sites: ['https://example.test'] },
    { conversationId: 1 },
    {},
  );
  assert.equal(res.isError, true);
  assert.match(res.output[0].text, /The saved sign-in could not be fetched/);
  assertLogged(logs, /^sidecar: browser relay sign-in redeem failed: Error: /, 'browserRelay.signIn');
});
