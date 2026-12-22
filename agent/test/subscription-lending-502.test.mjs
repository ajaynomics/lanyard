import assert from 'node:assert/strict';
import test from 'node:test';
import http from 'node:http';
import { once } from 'node:events';
import { join } from 'node:path';
import { AssistantMessageEventStream } from '@earendil-works/pi-ai';
import { lendingServer, borrowedCustody, lendPath } from '../subscription-lending.mjs';
import { claudeRouter, LENDER_RETRY_MS, USAGE_LIMIT_REFUSAL, CREDENTIAL_MISSING_REFUSAL } from '../claude-routes.mjs';
import { privateDir } from './processes.mjs';

const SECRET = 's'.repeat(40);
const LEND_PATH = lendPath('anthropic');
const HOUR = 60 * 60 * 1000;
const EMPTY_USAGE = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };

async function startSocketServer(t, name, handler) {
  const socketPath = join(await privateDir('lend-502-'), `${name}.sock`);
  const sockets = new Set();
  const server = http.createServer(handler);
  server.on('connection', socket => { sockets.add(socket); socket.on('close', () => sockets.delete(socket)); });
  server.listen(socketPath);
  await once(server, 'listening');
  t.after(async () => {
    const closed = new Promise(resolve => server.close(resolve));
    for (const socket of sockets) socket.destroy();
    await closed;
  });
  return socketPath;
}

async function startLender(t, name, tokenValue, clock) {
  const socketPath = join(await privateDir('lend-502-'), `${name}.sock`);
  const custody = {
    async accessToken() { return tokenValue; },
    async status() { return { expiresAt: new Date(clock.now + 10 * HOUR).toISOString() }; }
  };
  const lender = lendingServer({ socketPath, secret: SECRET, custody, lender: name });
  await lender.listen();
  t.after(() => lender.close());
  return socketPath;
}

const refusalOf = promise => promise.then(() => assert.fail('expected borrow to reject'), error => [error.message, error.refusal, error.code]);

function stubModels(seenTokens) {
  const stream = (model, _context, opts) => {
    seenTokens.push(opts.apiKey);
    const out = new AssistantMessageEventStream();
    queueMicrotask(() => {
      const message = { role: 'assistant', content: [{ type: 'text', text: `ok:${opts.apiKey}` }],
        api: model.api, provider: model.provider, model: model.id, usage: EMPTY_USAGE,
        stopReason: 'stop', timestamp: Date.now() };
      out.push({ type: 'done', reason: 'stop', message });
      out.end(message);
    });
    return out;
  };
  return { stream, streamSimple: stream };
}

test('HTTP 502 from a lending relay is classified as subscription_unavailable, while other errors fail closed', async t => {
  t.mock.method(console, 'error', () => {});

  const cases = [
    ['json-error', (_req, res) => { res.writeHead(502, { 'content-type': 'application/json' }); res.end(JSON.stringify({ error: 'bad_gateway' })); }],
    ['json-lender', (_req, res) => { res.writeHead(502, { 'content-type': 'application/json' }); res.end(JSON.stringify({ error: 'upstream_unreachable', lender: 'relay-a' })); }],
    ['plain-text', (_req, res) => { res.writeHead(502, { 'content-type': 'text/plain' }); res.end('Bad Gateway'); }],
    ['empty-body', (_req, res) => { res.writeHead(502); res.end(); }]
  ];

  for (const [label, handler] of cases) {
    const socketPath = await startSocketServer(t, label, handler);
    const borrower = borrowedCustody({ socketPath, secret: SECRET });
    const [message, refusal, code] = await refusalOf(borrower.accessToken());
    assert.match(message, /no fallback/, label);
    assert.equal(refusal, 'subscription_unavailable', `${label}: expected subscription_unavailable refusal`);
    assert.equal(code, undefined, `${label}: HTTP 502 must not spoof a socket error code`);
    const status = await borrower.status();
    assert.equal(status.connected, false, label);
    if (label === 'json-lender') assert.equal(status.lender, 'relay-a');
  }

  // Non-502/503 HTTP errors stay unlabelled even if their body mentions subscription_unavailable.
  for (const status of [401, 403, 404, 500]) {
    const socketPath = await startSocketServer(t, `http-${status}`, (_req, res) => {
      res.writeHead(status, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: 'subscription_unavailable' }));
    });
    const [, refusal, code] = await refusalOf(borrowedCustody({ socketPath, secret: SECRET }).accessToken());
    assert.deepEqual([refusal, code], [undefined, undefined], `HTTP ${status} must not set refusal`);
  }

  // HTTP 503 preserves the lender's own refusal string.
  const custom503 = await startSocketServer(t, 'http-503-custom', (_req, res) => {
    res.writeHead(503, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ error: 'custom_refusal' }));
  });
  const [, refusal503, code503] = await refusalOf(borrowedCustody({ socketPath: custom503, secret: SECRET }).accessToken());
  assert.deepEqual([refusal503, code503], ['custom_refusal', undefined]);
});

test('claudeRouter skips a lender relay answering HTTP 502, holds it for LENDER_RETRY_MS, and recovers after the hold', async t => {
  t.mock.method(console, 'error', () => {});
  const clock = { now: Date.now() };
  let primaryDown = true;
  let primaryHits = 0;

  const primarySocket = await startSocketServer(t, 'primary-relay', (req, res) => {
    primaryHits++;
    if (primaryDown) {
      res.writeHead(502, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: 'bad_gateway' }));
      return;
    }
    assert.equal(req.url, LEND_PATH);
    assert.equal(req.headers.authorization, `Bearer ${SECRET}`);
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ access: 'sk-ant-oat01-primary-padding', expiresAt: new Date(clock.now + 10 * HOUR).toISOString(), lender: 'primary' }));
  });
  const spareSocket = await startLender(t, 'spare', 'sk-ant-oat01-spare-padding', clock);

  const logged = [];
  const router = claudeRouter(
    [{ name: 'primary', socketPath: primarySocket }, { name: 'spare', socketPath: spareSocket }],
    { secret: SECRET, now: () => clock.now, log: line => logged.push(line) }
  );
  const seenTokens = [];
  const wrapped = router.wrap(stubModels(seenTokens), async () => 'primary');
  const model = { provider: 'anthropic', api: 'anthropic-messages', id: 'claude-sonnet-5-5' };

  // Primary returns 502 -> falls back cleanly to spare.
  const first = await wrapped.complete(model, { messages: [] }, { sessionId: 'conv-1' });
  assert.equal(first.stopReason, 'stop', first.errorMessage);
  assert.deepEqual(seenTokens, ['sk-ant-oat01-spare-padding']);
  assert.equal(primaryHits, 1);
  assert.deepEqual((await router.custody.status()).routes.map(r => [r.name, r.state, r.fallback]), [
    ['primary', 'limited', false],
    ['spare', 'active', true]
  ]);

  // Inside LENDER_RETRY_MS, primary is held and not re-asked.
  clock.now += LENDER_RETRY_MS - 1000;
  const second = await wrapped.complete(model, { messages: [] }, { sessionId: 'conv-1' });
  assert.equal(second.stopReason, 'stop', second.errorMessage);
  assert.deepEqual(seenTokens, ['sk-ant-oat01-spare-padding', 'sk-ant-oat01-spare-padding']);
  assert.equal(primaryHits, 1, 'held primary route must not be asked again before LENDER_RETRY_MS');

  // router.call() (web search) also skips a 502 route cleanly.
  const callTokens = [];
  const searchResult = await router.call('primary', async token => { callTokens.push(token); return 'searched'; });
  assert.equal(searchResult, 'searched');
  assert.deepEqual(callTokens, ['sk-ant-oat01-spare-padding']);

  // Once the hold expires and the upstream lender returns, traffic goes back to primary.
  primaryDown = false;
  clock.now += 2000;
  const third = await wrapped.complete(model, { messages: [] }, { sessionId: 'conv-1' });
  assert.equal(third.stopReason, 'stop', third.errorMessage);
  assert.deepEqual(seenTokens.at(-1), 'sk-ant-oat01-primary-padding');
  assert.equal(primaryHits, 2);
  assert.deepEqual((await router.custody.status()).routes.map(r => [r.name, r.state, r.fallback]), [
    ['primary', 'active', false],
    ['spare', 'standby', false]
  ]);
});

test('all routes returning HTTP 502 end as usage_limit_refused (and lender_unreachable on call), while 401 fails closed as credential_missing', async t => {
  t.mock.method(console, 'error', () => {});
  const clock = { now: Date.now() };
  let firstHits = 0, secondHits = 0;

  const first502 = await startSocketServer(t, 'all-502-a', (_req, res) => {
    firstHits++;
    res.writeHead(502, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ error: 'bad_gateway' }));
  });
  const second502 = await startSocketServer(t, 'all-502-b', (_req, res) => {
    secondHits++;
    res.writeHead(502);
    res.end();
  });

  const router502 = claudeRouter(
    [{ name: 'first', socketPath: first502 }, { name: 'second', socketPath: second502 }],
    { secret: SECRET, now: () => clock.now, log: () => {} }
  );
  const seen502 = [];
  const wrapped502 = router502.wrap(stubModels(seen502), async () => 'first');
  const model = { provider: 'anthropic', api: 'anthropic-messages', id: 'claude-sonnet-5-5' };

  const failed = await wrapped502.complete(model, { messages: [] }, { sessionId: 'conv-2' });
  assert.equal(failed.stopReason, 'error');
  assert.equal(failed.errorMessage, USAGE_LIMIT_REFUSAL);
  assert.deepEqual(seen502, []);
  assert.deepEqual([firstHits, secondHits], [1, 1], 'each 502 route tried once');

  await assert.rejects(
    router502.call('first', async () => assert.fail('must not run without token')),
    error => error.code === 'lender_unreachable'
  );

  // Contrast: HTTP 401 (bad secret) must NOT fall back to spare.
  let spareHits = 0;
  const badSecret = await startSocketServer(t, 'auth-401', (_req, res) => {
    res.writeHead(401, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ error: 'unauthorized' }));
  });
  const spare = await startSocketServer(t, 'spare-untouched', (_req, res) => {
    spareHits++;
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ access: 'sk-ant-oat01-spare-padding', expiresAt: new Date(clock.now + 10 * HOUR).toISOString(), lender: 'spare' }));
  });
  const router401 = claudeRouter(
    [{ name: 'first', socketPath: badSecret }, { name: 'spare', socketPath: spare }],
    { secret: SECRET, now: () => clock.now, log: () => {} }
  );
  const seen401 = [];
  const wrapped401 = router401.wrap(stubModels(seen401), async () => 'first');
  const denied = await wrapped401.complete(model, { messages: [] }, { sessionId: 'conv-3' });
  assert.equal(denied.stopReason, 'error');
  assert.equal(denied.errorMessage, CREDENTIAL_MISSING_REFUSAL);
  assert.deepEqual(seen401, []);
  assert.equal(spareHits, 0, '401 must fail closed and never cross to spare');
});
