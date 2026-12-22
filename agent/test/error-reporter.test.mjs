import assert from 'node:assert/strict';
import http from 'node:http';
import test from 'node:test';
import { claudeRouter, LENDER_RETRY_MS, PROBE_MS } from '../claude-routes.mjs';
import { railsCallbacks, createErrorReporter } from '../server.mjs';

const RAILS_TOKEN = 'rails-token-0123456789abcdef';

async function startFakeRails(t, handler) {
  const received = [];
  const server = http.createServer((request, response) => {
    const chunks = [];
    request.on('data', chunk => chunks.push(chunk));
    request.on('end', () => {
      const body = Buffer.concat(chunks).toString('utf8');
      received.push({
        method: request.method,
        url: request.url,
        authorization: request.headers.authorization,
        body: body ? JSON.parse(body) : null,
      });
      handler(request, response, received);
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => server.close(resolve)));
  const { port } = server.address();
  return { url: `http://127.0.0.1:${port}`, received };
}

test('createErrorReporter logs synchronously and POSTs bounded operator errors to Rails /agent/errors without blocking', async t => {
  let resolveHit;
  const hit = new Promise(resolve => { resolveHit = resolve; });
  const rails = await startFakeRails(t, (_req, res) => {
    res.writeHead(204);
    res.end();
    resolveHit();
  });

  const callbacks = railsCallbacks({ railsUrl: rails.url, railsToken: RAILS_TOKEN });
  const logged = [];
  const logError = createErrorReporter({ reportError: callbacks.reportError, log: line => logged.push(line) });

  const longLine = `sidecar: ERROR: Claude own route primary refused 3 times in a row (HTTP 401); ${'z'.repeat(250)}`;
  const returned = logError(longLine, { category: 'claude_route_refused' });
  assert.equal(returned, undefined, 'fire-and-forget: never returns a promise to await on a turn path');
  assert.deepEqual(logged, [longLine], 'writes to log immediately');

  await hit;
  assert.equal(rails.received.length, 1);
  assert.equal(rails.received[0].method, 'POST');
  assert.equal(rails.received[0].url, '/agent/errors');
  assert.equal(rails.received[0].authorization, `Bearer ${RAILS_TOKEN}`);
  assert.deepEqual(rails.received[0].body, {
    category: 'claude_route_refused',
    message: longLine.slice(0, 200),
  });

  // Lines without an operator category stay local logs and never post to Rails.
  logError('sidecar: ordinary diagnostic');
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(rails.received.length, 1);
});

test('createErrorReporter swallows Rails 503 and transport failures, logs locally, and never retries', async t => {
  let resolveHit;
  const hit = new Promise(resolve => { resolveHit = resolve; });
  const rails = await startFakeRails(t, (_req, res) => {
    res.writeHead(503, { 'content-type': 'application/json' });
    res.end('{"error":"down"}');
    resolveHit();
  });

  const callbacks = railsCallbacks({ railsUrl: rails.url, railsToken: RAILS_TOKEN });
  const logged = [];
  let resolveFailLog;
  const failLogged = new Promise(resolve => { resolveFailLog = resolve; });
  const logError = createErrorReporter({
    reportError: callbacks.reportError,
    log: line => {
      logged.push(line);
      if (line.includes('error report failed')) resolveFailLog(line);
    },
  });

  const line = 'sidecar: ERROR: Claude own route primary refused 3 times in a row (HTTP 403)';
  assert.equal(logError(line, { category: 'claude_route_refused' }), undefined);

  await hit;
  const failureLine = await failLogged;
  assert.match(failureLine, /sidecar: error report failed \(claude_route_refused\): Error: /);
  assert.equal(rails.received.length, 1, 'no retry on 503');
  assert.equal(logged[0], line);
});

test('createErrorReporter logs the error of a failed report whole', async () => {
  const logged = [];
  let resolveFailLog;
  const failLogged = new Promise(resolve => { resolveFailLog = resolve; });
  const logError = createErrorReporter({
    reportError: async () => { throw Object.assign(new Error('sensitive raw body text'), { status: 403 }); },
    log: line => {
      logged.push(line);
      if (line.includes('error report failed')) resolveFailLog(line);
    },
  });

  logError('sidecar: ERROR: computer b23-c12 image report failed: Error (HTTP 403)', { category: 'sprite_image_report_failed' });
  const failureLine = await failLogged;
  assert.match(failureLine, /sidecar: error report failed \(sprite_image_report_failed\): Error: sensitive raw body text \(HTTP 403\)$/);
});

test('createErrorReporter logs locally and never calls reportError when category is missing or empty', async () => {
  const logged = [];
  const reported = [];
  const logError = createErrorReporter({
    reportError: data => { reported.push(data); return Promise.resolve(); },
    log: line => logged.push(line),
  });

  logError('plain warning without options');
  logError('warning with empty category', { category: '' });
  logError('warning with undefined category', { category: undefined });
  await Promise.resolve();
  await Promise.resolve();

  assert.deepEqual(logged, [
    'plain warning without options',
    'warning with empty category',
    'warning with undefined category',
  ]);
  assert.equal(reported.length, 0, 'omitted or empty category must not call reportError');
});

test('claudeRouter reports claude_route_refused once on 3 consecutive 401s, and only logs a 429 cap, once per episode', async t => {
  const rails = await startFakeRails(t, (_req, res) => {
    res.writeHead(204);
    res.end();
  });
  const callbacks = railsCallbacks({ railsUrl: rails.url, railsToken: RAILS_TOKEN });
  const pending = [];
  const logged = [];
  const logError = createErrorReporter({
    reportError: data => {
      const request = callbacks.reportError(data);
      pending.push(request);
      return request;
    },
    log: line => logged.push(line),
  });
  const flushReports = async () => {
    await Promise.resolve();
    await Promise.all(pending);
  };

  const ownSocket = '/tmp/claude-route-test-own.sock';
  const own = {
    socketPath: ownSocket,
    lender: 'self',
    custody: {
      accessToken: async () => 'tok-primary',
      status: async () => ({ connected: true }),
    },
  };

  let clock = 1_700_000_000_000;
  const router = claudeRouter([{ name: 'primary', socketPath: ownSocket }], {
    secret: 'test-secret',
    own,
    now: () => clock,
    log: () => {},
    logError,
  });

  const callWithStatus = status => router.call('primary', async (_token, fetch) => {
    const response = await fetch('http://api.example.test/v1/messages');
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
  }, { fetch: async () => new Response('', { status }) });

  for (let i = 0; i < 2; i++) {
    await assert.rejects(callWithStatus(401), /HTTP 401/);
    await flushReports();
    assert.equal(rails.received.length, 0, `no report before 3rd 401 (call ${i + 1})`);
    clock += LENDER_RETRY_MS + 1;
  }

  await assert.rejects(callWithStatus(401), /HTTP 401/);
  await flushReports();
  assert.equal(rails.received.length, 1, '3rd consecutive 401 reports once to /agent/errors');
  assert.equal(rails.received[0].method, 'POST');
  assert.equal(rails.received[0].url, '/agent/errors');
  assert.equal(rails.received[0].authorization, `Bearer ${RAILS_TOKEN}`);
  assert.equal(rails.received[0].body.category, 'claude_route_refused');
  assert.match(rails.received[0].body.message, /^sidecar: ERROR: Claude own route primary refused 3 times in a row \(HTTP 401\)/);

  // A 4th consecutive 401 does not report a second time.
  clock += LENDER_RETRY_MS + 1;
  await assert.rejects(callWithStatus(401), /HTTP 401/);
  await flushReports();
  assert.equal(rails.received.length, 1, '4th consecutive 401 does not repeat report');

  // A 429 usage-limit cap is expected (calls go to the next route until it resets): it is logged once per cap
  // episode and never reported, neither as claude_route_capped nor as claude_route_refused (GlitchTip 2538).
  logged.length = 0;
  let clock429 = 1_700_000_000_000;
  const limitedRouter = claudeRouter([{ name: 'primary', socketPath: ownSocket }], {
    secret: 'test-secret',
    own,
    now: () => clock429,
    log: () => {},
    logError,
  });
  for (let i = 0; i < 3; i++) {
    await assert.rejects(limitedRouter.call('primary', async (_token, fetch) => {
      const response = await fetch('http://api.example.test/v1/messages');
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
    }, { fetch: async () => new Response('', { status: 429 }) }), /HTTP 429/);
    clock429 += PROBE_MS + 1;
  }
  await flushReports();
  assert.equal(rails.received.length, 1, 'a 429 episode reports nothing; only the 401s above did');
  assert.equal(rails.received.filter(r => r.body.category === 'claude_route_capped').length, 0, '429s never report claude_route_capped');
  assert.equal(rails.received.filter(r => r.body.category === 'claude_route_refused').length, 1, '429s never report claude_route_refused');
  const capped = logged.filter(line => /^sidecar: Claude own route primary capped \(HTTP 429\)/.test(line));
  assert.equal(capped.length, 1, `the cap is logged once per episode: ${JSON.stringify(logged)}`);
});
