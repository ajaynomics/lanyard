import assert from 'node:assert/strict';
import { formatError } from '../error-code.mjs';
import http from 'node:http';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { claudeRouter } from '../claude-routes.mjs';
import { createRuntime, productionModels } from '../runtime.mjs';
import { createServer } from '../server.mjs';
import { browserRelay } from '../browser-relay.mjs';
import { sandboxBrowser } from '../sandbox-browser.mjs';
import { webFetchExtension } from '../web-fetch.mjs';
import { digest } from '../state.mjs';
import { scriptedProvider } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';

const CANARY_TOKEN = 'synthetic-canary-marker';
const canaryError = (path, props) => Object.assign(new Error(`https://auth.example.test/${path}?token=${CANARY_TOKEN}`), props);
// Each failure is logged with its error whole, message and all.
const assertLogged = (lines, pattern, label) => {
  assert.ok(lines.some(line => pattern.test(line)), `expected ${label} matching ${pattern}, got: ${JSON.stringify(lines)}`);
};

test('formatError logs an error whole: class, message, HTTP status, code and cause', () => {
  assert.equal(formatError(Object.assign(new Error('http_error'), { status: 401 })), 'Error: http_error (HTTP 401)');
  assert.equal(formatError(Object.assign(new TypeError(`https://auth.example.test/cb?token=${CANARY_TOKEN}`), { code: 'ECONNRESET' })),
    `TypeError: https://auth.example.test/cb?token=${CANARY_TOKEN} (ECONNRESET)`);
  assert.equal(formatError(Object.assign(new Error('lender down'), { code: 'lender_unreachable', status: 502 })), 'Error: lender down (HTTP 502) (lender_unreachable)');
  const refused = Object.assign(new Error('connect ECONNREFUSED 127.0.0.1:3000'), { code: 'ECONNREFUSED' });
  assert.equal(formatError(new TypeError('fetch failed', { cause: refused })),
    'TypeError: fetch failed (cause: Error: connect ECONNREFUSED 127.0.0.1:3000 (ECONNREFUSED))');
  assert.equal(formatError(new DOMException('aborted', 'AbortError')), 'AbortError: aborted');
  assert.equal(formatError('plain words'), 'plain words');
});

test('claudeRouter logs own status errors, non-lender accessToken errors, and routeOf lookup failures without raw error text', async () => {
  const logs = [];
  const errors = [];
  const own = {
    lender: 'primary',
    socketPath: '/tmp/own.sock',
    custody: {
      status: async () => { throw Object.assign(new TypeError(`https://auth.example.test/status?token=${CANARY_TOKEN}`), { code: 'ECONNRESET' }); },
      accessToken: async () => { throw canaryError('token', { status: 503 }); },
    },
  };
  const router = claudeRouter([{ name: 'primary', socketPath: '/tmp/own.sock' }], {
    secret: 's'.repeat(40),
    own,
    log: line => logs.push(String(line)),
    logError: line => errors.push(String(line)),
  });

  // 1. ownRoute.status() failure logs
  const status = await router.custody.status();
  assert.equal(status.connected, false);
  assertLogged(logs, /Claude own route primary status check failed: TypeError: https:\/\/auth\.example\.test\/status\?token=synthetic-canary-marker \(ECONNRESET\)$/, 'ownRoute.status');

  // 2. routeOf() failure logs via logError AND non-subscription_unavailable tokenOf failure logs
  logs.length = 0;
  const wrapped = router.wrap({
    stream: (_model, _ctx, opts) => {
      throw new Error(`called:${opts.apiKey}`);
    },
    streamSimple: () => { throw new Error('unused'); },
  }, async () => { throw canaryError('route', { code: 'ENOENT' }); });

  const model = { provider: 'anthropic', api: 'anthropic-messages', id: 'claude-sonnet-5-5' };
  const result = await wrapped.stream(model, {}, { sessionId: 'conv-9' }).result();
  assert.equal(result.stopReason, 'error');
  assertLogged(errors, /Claude route lookup failed for session conv-9: Error: /, 'routeOf');
  assertLogged(logs, /Claude own route primary token read failed: Error: https:\/\/auth\.example\.test\/token\?token=synthetic-canary-marker \(HTTP 503\)$/, 'ownRoute.accessToken');
});

test('server GET /v1/models logs subscription status failures with safe class/status instead of raw error text', async t => {
  const cwd = await privateDir('omakase-loud-server-');
  const logged = [];
  const srv = await createServer(
    { storePath: join(cwd, 'state.sqlite'), sidecarToken: 'sidecar-token-0123456789', railsToken: 'rails-token-0123456789' },
    {
      ...scriptedProvider([]),
      authorize: async s => ({ ...s, allowed: true, cwd }),
      invoke: async () => ({ status: 'done', result: {} }),
      logError: line => logged.push(String(line)),
    },
  );
  t.after(() => srv.close());
  srv.runtime.subscriptions = {
    'openai-codex': { status: async () => { throw canaryError('sub-status', { status: 502 }); } },
  };
  const { port } = await srv.listen(0);
  const res = await fetch(`http://127.0.0.1:${port}/v1/models`, {
    headers: { authorization: 'Bearer sidecar-token-0123456789' },
  });
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.deepEqual(body.signedIn, []);
  assertLogged(logged, /subscription openai-codex status check failed: Error: /, 'signedIn');
});

test('browserRelay and sandboxBrowser log targetFor lookup failures without raw error text', async () => {
  const relayLogs = [];
  const relay = browserRelay(
    async () => { throw canaryError('relay-target', { code: 'ETIMEDOUT' }); },
    { run: async () => null, log: line => relayLogs.push(String(line)) },
  );
  const relayRes = await relay.visit.execute({ url: 'https://example.test' }, {}, {});
  assert.equal(relayRes.isError, true);
  assertLogged(relayLogs, /browser relay target lookup failed: Error: /, 'browserRelay.target');

  const sandboxLogs = [];
  const sandbox = sandboxBrowser(
    async () => { throw canaryError('sandbox-target', { code: 'ETIMEDOUT' }); },
    { log: line => sandboxLogs.push(String(line)) },
  );
  const sandboxRes = await sandbox.visit.execute({ url: 'https://example.test' }, {}, {});
  assert.equal(sandboxRes.isError, true);
  assertLogged(sandboxLogs, /sandbox browser target lookup failed: Error: /, 'sandboxBrowser.target');
});

test('webFetchExtension refuses the Gemini grant when reserve throws and logs safe class/status', async () => {
  const logs = [];
  const urls = [];
  const ext = webFetchExtension({
    credential: async () => ({ key: 'tok' }),
    reserve: async () => { throw canaryError('reserve', { status: 503 }); },
    lookup: async () => [{ address: '93.184.216.34', family: 4 }],
    fetch: async url => {
      urls.push(String(url));
      if (String(url).includes('interactions:createPerUserQuota')) {
        throw new Error('grant_fetch_must_not_run');
      }
      return new Response('hello world', { status: 200, headers: { 'content-type': 'text/plain' } });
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
  assert.ok(res.output[0].text.includes('hello world'));
  assertLogged(logs, /web_fetch permission check failed: Error: /, 'webFetch.reserve');
});

test('claudeRouter logs non-lender borrowed route tokenOf failures without raw error text', async t => {
  const dir = await privateDir('omakase-loud-claude-');
  const socketPath = join(dir, 'spare.sock');
  const server = http.createServer((_req, res) => {
    res.writeHead(500, { 'content-type': 'application/json' }).end(JSON.stringify({ error: 'internal_error' }));
  });
  await new Promise(resolve => server.listen(socketPath, resolve));
  t.after(() => new Promise(resolve => server.close(resolve)));

  const logs = [];
  const router = claudeRouter([{ name: 'spare', socketPath }], {
    secret: 's'.repeat(40),
    log: line => logs.push(String(line)),
  });
  const wrapped = router.wrap({
    stream: () => { throw new Error('unused'); },
    streamSimple: () => { throw new Error('unused'); },
  }, async () => undefined);
  const model = { provider: 'anthropic', api: 'anthropic-messages', id: 'claude-sonnet-5-5' };
  const result = await wrapped.stream(model, {}, { sessionId: 'conv-10' }).result();
  assert.equal(result.stopReason, 'error');
  assertLogged(logs, /Claude route spare token read failed: \w*Error\b/, 'borrowed.tokenOf');
});

test('productionModels credential read logs validated class and provider id only without secrets and still returns undefined', async () => {
  const dir = await privateDir('omakase-loud-cred-');
  const reported = [];
  const vaultKey = 'a'.repeat(64);
  const catalogue = productionModels({
    claudeSubscription: { file: join(dir, 'missing-vault.json'), vaultKey, environment: 'test' },
    logError: (line, opts) => reported.push({ line: String(line), category: opts?.category }),
  });

  // Real missing vault failure returns undefined and logs sanitized error + provider id.
  assert.equal(await catalogue.credential('anthropic'), undefined);
  assert.equal(reported.length, 1, JSON.stringify(reported));
  assert.equal(reported[0].category, 'credential_read_failed');
  assert.match(reported[0].line, /provider anthropic: \w*Error\b/);

  // Stubbed subscription accessToken and apiKey failures never leak canary secret, URL, or key prefix.
  catalogue.subscriptions.anthropic.accessToken = async () => {
    throw Object.assign(new TypeError(`https://auth.example.test/tok?secret=${CANARY_TOKEN}`), { code: 'ECONNRESET' });
  };
  catalogue.apiKeys['anthropic-api'].key = async () => {
    throw new RangeError(`sk-ant-api03-${CANARY_TOKEN}`);
  };

  assert.equal(await catalogue.credential('anthropic'), undefined);
  assert.equal(await catalogue.credential('anthropic-api'), undefined);
  assert.equal(reported.length, 3, JSON.stringify(reported));
  assert.equal(reported[1].category, 'credential_read_failed');
  assert.equal(reported[2].category, 'credential_read_failed');
  assert.match(reported[1].line, /provider anthropic: TypeError: /);
  assert.match(reported[2].line, /provider anthropic-api: RangeError: sk-ant-api03-synthetic-canary-marker$/);
});

test('createRuntime forwards dependencies.logError to productionModels on credential read failure', async t => {
  const dir = await privateDir('omakase-loud-runtime-cred-');
  const reported = [];
  const vaultKey = 'a'.repeat(64);
  const runtime = await createRuntime(
    {
      storePath: join(dir, 'state.sqlite'),
      limits: { maxRetries: 0, frameIntervalMs: 5 },
      claudeSubscription: { file: join(dir, 'missing-vault.json'), vaultKey, environment: 'test' },
    },
    {
      authorize: async requested => ({ ...requested, allowed: true, cwd: dir }),
      invoke: async () => ({ status: 'done', result: {} }),
      frame: async () => {},
      logError: (line, opts) => reported.push({ line: String(line), category: opts?.category }),
    },
  );
  t.after(() => runtime.close());

  const scope = { actorId: 'actor-1', workspaceId: 'ws-1' };
  const { id } = await runtime.create({ ...scope, requestId: 'create-1' });
  const body = {
    instructions: 'You are a fixture agent.',
    model: 'anthropic/claude-sonnet-5-5',
    thinkingLevel: 'off',
    capabilities: [],
    tools: [],
  };
  const submitted = await runtime.submit(id, {
    ...scope,
    requestId: 'req-1',
    content: 'hello',
    definition: { ...body, digest: digest(body) },
  });
  await (await runtime.harness.submission(submitted.id, ctx)).wait(ctx);

  const match = reported.find(entry => entry.category === 'credential_read_failed');
  assert.ok(match, `expected credential_read_failed entry, got: ${JSON.stringify(reported)}`);
  assert.match(match.line, /provider anthropic: \w*Error\b/);
});
