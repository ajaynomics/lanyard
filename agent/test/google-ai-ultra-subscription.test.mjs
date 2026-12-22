import assert from 'node:assert/strict';
import test from 'node:test';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { request } from 'node:http';
import { readFile, readdir } from 'node:fs/promises';
import { join } from 'node:path';
import {
  googleAiUltraOAuthProtocol,
  parseCompletion,
  createDpopKey,
  GOOGLE_AI_ULTRA_OAUTH,
  googleAiUltraClient,
} from '../google-ai-ultra-oauth.mjs';
import { GOOGLE_AI_ULTRA_PROVIDER } from '../google-ai-ultra-subscription.mjs';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createRuntime, productionModels } from '../runtime.mjs';
import { definition } from './rails-stand-in.mjs';
import { waitFor } from './wait-for.mjs';
import { createServer } from '../server.mjs';
import { privateDir, spawnGroup } from './processes.mjs';

const VAULT_KEY = 'a'.repeat(64);
const CLIENT = Object.freeze({ clientId: 'made-up-client.example.test', clientSecret: 'made-up-client-secret' });
const CLIENT_SETTINGS = Object.freeze({ googleAiUltraClientId: CLIENT.clientId, googleAiUltraClientSecret: CLIENT.clientSecret });
const STATE = 'b'.repeat(64);
const CHALLENGE = 'c'.repeat(43);
const NONCE = 'd'.repeat(64);
const VERIFIER = 'e'.repeat(64);
const json = (body, status = 200, headers = {}) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json', ...headers } });

const jwt = claims => ['{"alg":"RS256"}', JSON.stringify(claims), 'sig']
  .map(part => Buffer.from(part).toString('base64url')).join('.');

const decodeJwt = token => {
  const [h, p, s] = token.split('.');
  return {
    header: JSON.parse(Buffer.from(h, 'base64url').toString('utf8')),
    payload: JSON.parse(Buffer.from(p, 'base64url').toString('utf8')),
    signatureBytes: Buffer.from(s, 'base64url').length,
  };
};

const validIdToken = ({ nonce = NONCE, clientId = CLIENT.clientId, exp = Math.floor(Date.now() / 1000) + 3600, iss = 'https://accounts.google.com' } = {}) =>
  jwt({ iss, aud: clientId, nonce, exp, email: 'owner@example.test' });

test('the sign-in link carries the install\'s client, loopback /oauth2callback redirect, quota scope, S256 PKCE, state and nonce', () => {
  const protocol = googleAiUltraOAuthProtocol({ client: CLIENT, dispatch: () => { throw new Error('no network'); } });
  const link = new URL(protocol.authorize({ state: STATE, challenge: CHALLENGE, nonce: NONCE }));
  assert.equal(link.origin + link.pathname, 'https://accounts.google.com/o/oauth2/v2/auth');
  assert.deepEqual(Object.fromEntries(link.searchParams), {
    client_id: CLIENT.clientId,
    redirect_uri: GOOGLE_AI_ULTRA_OAUTH.redirectUri,
    response_type: 'code',
    scope: 'openid email profile https://www.googleapis.com/auth/generative-language.peruserquota',
    code_challenge: CHALLENGE,
    code_challenge_method: 'S256',
    state: STATE,
    nonce: NONCE,
  });
  assert.throws(() => protocol.authorize({ state: 'short', challenge: CHALLENGE, nonce: NONCE }), /Invalid OAuth start/);
  assert.throws(() => protocol.authorize({ state: STATE, challenge: CHALLENGE, nonce: 'short' }), /Invalid OAuth start/);
});

test('parseCompletion accepts the callback URL (decoding the code), query string, or code#state and rejects errors or missing state', () => {
  assert.deepEqual(
    parseCompletion(`  http://127.0.0.1:51121/oauth2callback?state=${STATE}&code=4%2F0Aabc&scope=openid  `),
    { code: '4/0Aabc', state: STATE },
  );
  assert.deepEqual(parseCompletion(`code=4%2F0Aabc&state=${STATE}`), { code: '4/0Aabc', state: STATE });
  assert.deepEqual(parseCompletion(`?code=4%2F0Aabc&state=${STATE}`), { code: '4/0Aabc', state: STATE });
  assert.deepEqual(parseCompletion(`4/0Aabc#${STATE}`), { code: '4/0Aabc', state: STATE });
  for (const bad of [
    '',
    'the-code',
    'http://127.0.0.1:51121/oauth2callback?code=4%2F0Aabc',
    `http://127.0.0.1:51121/oauth2callback?error=access_denied&state=${STATE}`,
    'a#b#c',
    '#state',
    42,
    undefined,
  ]) {
    assert.equal(parseCompletion(bad), null, String(bad));
  }
});

test('exchange sends pi\'s exact DPoP proof (jti=SHA-256(code), ES256 raw R||S) and validates scope and ID token', async () => {
  const sent = [];
  const nowMs = 1_800_000_000_000;
  const now = () => nowMs;
  const code = '4/0A-synthetic-code';
  let response = () => json({
    access_token: 'ya29.synthetic-access-token',
    refresh_token: '1//0-synthetic-refresh-token',
    expires_in: 3599,
    scope: GOOGLE_AI_ULTRA_OAUTH.scopes,
    id_token: validIdToken({ exp: Math.floor(nowMs / 1000) + 3600 }),
  });
  const protocol = googleAiUltraOAuthProtocol({ client: CLIENT,
    now,
    dispatch: async (url, init) => {
      sent.push({ url, headers: init.headers, form: Object.fromEntries(new URLSearchParams(String(init.body))) });
      return response();
    },
  });
  const credential = await protocol.exchange({ code, state: STATE, verifier: VERIFIER, nonce: NONCE });
  assert.equal(credential.access, 'ya29.synthetic-access-token');
  assert.equal(credential.refresh, '1//0-synthetic-refresh-token');
  assert.equal(credential.expires, nowMs + 3599 * 1000);
  assert.equal(credential.dpopKey.kty, 'EC');
  assert.equal(credential.dpopKey.crv, 'P-256');
  assert.equal(sent.length, 1);
  assert.equal(sent[0].url, GOOGLE_AI_ULTRA_OAUTH.tokenUrl);
  assert.deepEqual(sent[0].form, {
    grant_type: 'authorization_code',
    code,
    code_verifier: VERIFIER,
    redirect_uri: GOOGLE_AI_ULTRA_OAUTH.redirectUri,
    client_id: CLIENT.clientId,
    client_secret: CLIENT.clientSecret,
  });

  const proof = decodeJwt(sent[0].headers.DPoP);
  assert.equal(proof.header.typ, 'dpop+jwt');
  assert.equal(proof.header.alg, 'ES256');
  assert.equal(proof.header.jwk.d, undefined, 'DPoP header carries only the public JWK');
  assert.deepEqual(proof.header.jwk, {
    kty: credential.dpopKey.kty,
    crv: credential.dpopKey.crv,
    x: credential.dpopKey.x,
    y: credential.dpopKey.y,
  });
  const expectedJti = createHash('sha256').update(code).digest().toString('base64url');
  assert.equal(proof.payload.jti, expectedJti);
  assert.equal(proof.payload.htm, 'POST');
  assert.equal(proof.payload.htu, GOOGLE_AI_ULTRA_OAUTH.tokenUrl);
  assert.equal(proof.payload.iat, Math.floor(nowMs / 1000));
  assert.equal(proof.signatureBytes, 64, 'WebCrypto ES256 raw R||S signature is 64 bytes');

  // Missing quota scope is refused.
  response = () => json({
    access_token: 'ya29.synthetic-access-token',
    refresh_token: '1//0-synthetic-refresh-token',
    expires_in: 3599,
    scope: 'openid email profile',
    id_token: validIdToken({ exp: Math.floor(nowMs / 1000) + 3600 }),
  });
  await assert.rejects(protocol.exchange({ code, state: STATE, verifier: VERIFIER, nonce: NONCE }), /unconfirmed/);

  // Wrong nonce in ID token is refused.
  response = () => json({
    access_token: 'ya29.synthetic-access-token',
    refresh_token: '1//0-synthetic-refresh-token',
    expires_in: 3599,
    scope: GOOGLE_AI_ULTRA_OAUTH.scopes,
    id_token: validIdToken({ nonce: 'f'.repeat(64), exp: Math.floor(nowMs / 1000) + 3600 }),
  });
  await assert.rejects(protocol.exchange({ code, state: STATE, verifier: VERIFIER, nonce: NONCE }), /unconfirmed/);
});

test('refresh retries use_dpop_nonce and invalid_dpop_proof (server Date) in one refresh and keeps the working dpopNonce', async () => {
  const dpopKey = await createDpopKey();
  const nowMs = 1_800_000_000_000;
  const serverDate = 'Wed, 25 Nov 2026 12:00:00 GMT';
  const proofs = [];
  const responses = [
    json({ error: 'use_dpop_nonce' }, 400, { 'dpop-nonce': 'nonce-1', date: serverDate }),
    json({ error: 'invalid_dpop_proof' }, 400, { date: serverDate }),
    json({ access_token: 'ya29.refreshed-token-1', expires_in: 3599 }, 200),
  ];
  const protocol = googleAiUltraOAuthProtocol({ client: CLIENT,
    now: () => nowMs,
    dispatch: async (_url, init) => {
      proofs.push(decodeJwt(init.headers.DPoP).payload);
      return responses.shift();
    },
  });
  const next = await protocol.refresh('1//0-synthetic-refresh-token', {
    access: 'ya29.old-access-token',
    refresh: '1//0-synthetic-refresh-token',
    expires: 0,
    dpopKey,
  });
  assert.equal(proofs.length, 3);
  assert.deepEqual(proofs.map(p => p.nonce), [undefined, 'nonce-1', 'nonce-1']);
  assert.equal(proofs[2].iat, Math.floor(Date.parse(serverDate) / 1000));
  assert.notEqual(proofs[0].jti, proofs[1].jti);
  assert.notEqual(proofs[1].jti, proofs[2].jti);
  assert.equal(next.access, 'ya29.refreshed-token-1');
  assert.equal(next.refresh, '1//0-synthetic-refresh-token');
  assert.equal(next.dpopNonce, 'nonce-1', 'keeps working nonce when 200 omits DPoP-Nonce');

  // Final refusal (invalid_grant) is never retried.
  let calls = 0;
  const revoked = googleAiUltraOAuthProtocol({ client: CLIENT,
    now: () => nowMs,
    dispatch: async () => { calls++; return json({ error: 'invalid_grant' }, 400); },
  });
  await assert.rejects(revoked.refresh('1//0-synthetic-refresh-token', next), /unconfirmed/);
  assert.equal(calls, 1);
});

// Stand in for Google OAuth + Google Interactions inside this process.
function googleStandIn(t) {
  const seen = { tokens: [], interactions: [], expiresIn: 3599 };
  const passThrough = globalThis.fetch;
  let issued = 0;
  const frame = data => `event: ${data.event_type}\ndata: ${JSON.stringify(data)}\n\n`;
  globalThis.fetch = async (input, init = {}) => {
    const url = new URL(typeof input === 'string' || input instanceof URL ? input : input.url);
    if (url.hostname === '127.0.0.1') return passThrough(input, init);
    if (url.href === GOOGLE_AI_ULTRA_OAUTH.tokenUrl) {
      const form = Object.fromEntries(new URLSearchParams(String(init.body)));
      const headers = new Headers(init.headers);
      seen.tokens.push({ form, dpop: headers.get('dpop') });
      if (form.grant_type === 'refresh_token' && seen.tokens.filter(x => x.form.grant_type === 'refresh_token').length === 1) {
        return json({ error: 'use_dpop_nonce' }, 400, { 'dpop-nonce': 'nonce-live-1' });
      }
      issued += 1;
      const body = {
        access_token: `ya29.synthetic-access-${issued}`,
        refresh_token: `1//0-synthetic-refresh-${issued}`,
        expires_in: seen.expiresIn,
        scope: GOOGLE_AI_ULTRA_OAUTH.scopes,
        ...(form.grant_type === 'authorization_code' ? { id_token: validIdToken({ nonce: seen.expectedNonce }) } : {}),
      };
      return json(body, 200, { 'dpop-nonce': `nonce-live-${issued}` });
    }
    if (url.href === 'https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota') {
      const headers = new Headers(init.headers);
      seen.interactions.push({ headers, body: JSON.parse(String(init.body)) });
      if (seen.hang) return new Promise((_, reject) => { init.signal?.addEventListener('abort', () => reject(init.signal.reason), { once: true }); });
      return new Response([
        frame({ event_type: 'step.start', index: 0, step: { type: 'model_output' } }),
        frame({ event_type: 'step.delta', index: 0, delta: { type: 'text', text: 'Hello from Neon' } }),
        frame({ event_type: 'step.stop', index: 0 }),
        frame({
          event_type: 'interaction.completed',
          interaction: {
            status: 'completed',
            usage: { total_tokens: 12, total_input_tokens: 8, total_cached_tokens: 0, total_output_tokens: 4, total_thought_tokens: 0 },
          },
        }),
        'event: done\ndata: [DONE]\n\n',
      ].join(''), { status: 200, headers: { 'content-type': 'text/event-stream' } });
    }
    throw new Error(`unexpected request to ${url.href}`);
  };
  t.after(() => { globalThis.fetch = passThrough; });
  return seen;
}

test('console lifecycle and live google-interactions request on gemini-4-neon: Bearer only, Pi User-Agent, DPoP refresh', async t => {
  const google = googleStandIn(t);
  const cwd = await privateDir('omakase-google-ai-ultra-');
  const file = join(cwd, 'subscriptions.json');
  const custody = { file, vaultKey: VAULT_KEY, environment: 'test' };
  const server = await createServer(
    { storePath: join(cwd, 'state.sqlite'), sidecarToken: 'synthetic-sidecar-token-123', railsToken: 'different-rails-token', claudeSubscription: custody, ...CLIENT_SETTINGS },
    { authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: async () => ({ status: 'done', result: {} }) },
  );
  t.after(() => server.close());
  assert.equal(server.readiness().ready, true);
  const { port } = await server.listen(0);
  const headers = { authorization: 'Bearer synthetic-sidecar-token-123', 'content-type': 'application/json' };
  const call = async (path, payload) => {
    const response = await fetch(`http://127.0.0.1:${port}/v1/subscriptions/${path}`, payload ? { method: 'POST', headers, body: JSON.stringify(payload) } : { headers });
    return { status: response.status, data: await response.json() };
  };
  const modelsRes = async () => (await fetch(`http://127.0.0.1:${port}/v1/models`, { headers })).json();

  const before = await call(GOOGLE_AI_ULTRA_PROVIDER);
  assert.equal(before.status, 200);
  assert.equal(before.data.connected, false);
  const catalogue = await modelsRes();
  assert.deepEqual(catalogue.signedIn, []);
  const neon = catalogue.models.find(m => m.id === 'google-ai-ultra/gemini-4-neon');
  assert.ok(neon, 'google-ai-ultra/gemini-4-neon is offered in catalogue');
  assert.deepEqual(neon.thinkingLevels, ['low', 'medium', 'high', 'xhigh']);

  const started = await call(`${GOOGLE_AI_ULTRA_PROVIDER}/start`, { version: before.data.version });
  assert.equal(started.status, 200);
  const authUrl = new URL(started.data.authorizationUrl);
  assert.equal(authUrl.origin + authUrl.pathname, GOOGLE_AI_ULTRA_OAUTH.authorizeUrl);
  google.expectedNonce = authUrl.searchParams.get('nonce');
  const state = authUrl.searchParams.get('state');
  const pasted = `${GOOGLE_AI_ULTRA_OAUTH.redirectUri}?state=${state}&code=4%2F0A-console-code&scope=${encodeURIComponent(GOOGLE_AI_ULTRA_OAUTH.scopes)}`;

  const finished = await call(`${GOOGLE_AI_ULTRA_PROVIDER}/finish`, {
    version: started.data.version,
    id: started.data.pending.id,
    code: pasted,
  });
  assert.equal(finished.status, 200);
  assert.equal(finished.data.connected, true);
  assert.deepEqual((await modelsRes()).signedIn, [GOOGLE_AI_ULTRA_PROVIDER]);

  const sealed = JSON.parse(await readFile(file, 'utf8'));
  assert.ok(Object.keys(sealed).includes('subscription:oauth:v1:["durable-assistants","test","durable-assistants","google-ai-ultra"]'));

  // Now run a model call through productionModels with an already-due token so refresh + DPoP nonce retry + interactions call all run.
  const runFile = join(cwd, 'run.json');
  const { models, routes, subscriptions } = productionModels({ claudeSubscription: { file: runFile, vaultKey: VAULT_KEY, environment: 'test' }, ...CLIENT_SETTINGS });
  assert.ok(routes.some(r => r.provider === GOOGLE_AI_ULTRA_PROVIDER && r.modelId === 'gemini-4-neon'));
  const model = models.getModel(GOOGLE_AI_ULTRA_PROVIDER, 'gemini-4-neon');
  assert.equal((await models.completeSimple(model, { systemPrompt: 'Hi', messages: [{ role: 'user', content: 'hi', timestamp: 1 }] })).stopReason, 'error');
  assert.equal(google.interactions.length, 0, 'signed out sends nothing');

  google.expiresIn = 120; // due for refresh (< 5 min)
  const ultra = subscriptions[GOOGLE_AI_ULTRA_PROVIDER];
  const s2 = await ultra.start((await ultra.status()).version);
  const u2 = new URL(s2.data.authorizationUrl);
  google.expectedNonce = u2.searchParams.get('nonce');
  await ultra.finish({ id: s2.data.pending.id, code: `${GOOGLE_AI_ULTRA_OAUTH.redirectUri}?state=${u2.searchParams.get('state')}&code=4%2F0A-run-code` }, s2.data.version);
  google.expiresIn = 3599;

  const reply = await models.completeSimple(
    model,
    { systemPrompt: 'You are an assistant.', messages: [{ role: 'user', content: 'Say hi', timestamp: 1 }] },
    { reasoning: 'xhigh', maxRetries: 0 },
  );
  assert.equal(reply.stopReason, 'stop', reply.errorMessage);
  assert.equal(reply.content.find(b => b.type === 'text')?.text, 'Hello from Neon');
  assert.equal(google.interactions.length, 1);
  const req = google.interactions[0];
  assert.equal(req.headers.get('authorization'), 'Bearer ya29.synthetic-access-3', 'uses refreshed access token');
  assert.equal(req.headers.get('dpop'), null, 'model calls never send DPoP');
  assert.match(req.headers.get('user-agent') ?? '', /^pi\/1\.10\.0 \(/, 'uses pi User-Agent');
  assert.equal(req.body.model, 'gemini-4-neon');
  assert.equal(req.body.store, false);
  assert.equal(req.body.stream, true);
  assert.equal(req.body.generation_config.thinking_level, 'xhigh');

  const now = await call(GOOGLE_AI_ULTRA_PROVIDER);
  assert.equal((await call(`${GOOGLE_AI_ULTRA_PROVIDER}/disconnect`, { version: now.data.version })).data.connected, false);
  assert.deepEqual((await modelsRes()).signedIn, []);
});

test('googleAiUltraOAuthProtocol logs JSON errors, status and DPoP retry reasons without leaking tokens, nonces or secrets', async t => {
  const errors = [];
  t.mock.method(console, 'error', line => errors.push(String(line)));
  const secretAccess = 'ya29.secret-body-token-leak', nonceSecret = 'secret-dpop-nonce-xyz', rt = '1//0-secret-refresh';

  const badJsonProto = googleAiUltraOAuthProtocol({ client: CLIENT,
    dispatch: async () => new Response(`not-json-${secretAccess}`, { status: 502 }),
  });
  await assert.rejects(badJsonProto.exchange({ code: '4/0A-secret-code', verifier: VERIFIER, nonce: NONCE }), /OAuth outcome unconfirmed/);
  assert.ok(errors.some(line => /oauth: invalid provider reply \(SyntaxError\)/.test(line)), errors.join('\n'));
  assert.ok(errors.some(line => /google-ai-ultra-oauth: invalid token JSON \(HTTP 502: Error\)/.test(line)), errors.join('\n'));
  assert.ok(errors.some(line => /google-ai-ultra-oauth: token exchange failed \(Error HTTP 502\)/.test(line)), errors.join('\n'));

  errors.length = 0;
  const dpopKey = await createDpopKey();
  let callNum = 0;
  const retryProto = googleAiUltraOAuthProtocol({ client: CLIENT,
    dispatch: async () => {
      callNum += 1;
      if (callNum === 1) return json({ error: 'use_dpop_nonce' }, 400, { 'dpop-nonce': nonceSecret });
      if (callNum === 2) return json({ error: 'invalid_dpop_proof' }, 400, { Date: 'Wed, 15 Jan 2031 00:00:00 GMT' });
      return json({ error: 'invalid_grant' }, 400);
    },
  });
  await assert.rejects(retryProto.refresh(rt, { dpopKey }), /OAuth outcome unconfirmed/);
  assert.ok(errors.some(line => /google-ai-ultra-oauth: retrying refresh after use_dpop_nonce \(attempt 1\)/.test(line)), errors.join('\n'));
  assert.ok(errors.some(line => /google-ai-ultra-oauth: retrying refresh after invalid_dpop_proof \(attempt 2\)/.test(line)), errors.join('\n'));
  assert.ok(errors.some(line => /google-ai-ultra-oauth: token refresh failed \(Error HTTP 400\)/.test(line)), errors.join('\n'));
  assert.equal(errors.some(line => line.includes(secretAccess) || line.includes(nonceSecret) || line.includes(rt) || line.includes('4/0A-secret-code')), false, errors.join('\n'));
});

// The OAuth client is the install's setting (GOOGLE_AI_ULTRA_CLIENT_ID and _SECRET), never in this repository.
test('with no OAuth client set, the plan is not offered: its console says so, its models are absent, and the rest runs', async t => {
  const cwd = await privateDir('omakase-google-ai-ultra-off-');
  const server = await createServer(
    { storePath: join(cwd, 'state.sqlite'), sidecarToken: 'synthetic-sidecar-token-123', railsToken: 'different-rails-token',
      claudeSubscription: { file: join(cwd, 'subscriptions.json'), vaultKey: VAULT_KEY, environment: 'test' } },
    { authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: async () => ({ status: 'done', result: {} }) },
  );
  t.after(() => server.close());
  assert.equal(server.readiness().ready, true);
  const { port } = await server.listen(0);
  const headers = { authorization: 'Bearer synthetic-sidecar-token-123', 'content-type': 'application/json' };
  const ask = async (path, init = {}) => {
    const response = await fetch(`http://127.0.0.1:${port}/v1/${path}`, { headers, ...init });
    return { status: response.status, data: await response.json() };
  };

  for (const [path, init] of [[GOOGLE_AI_ULTRA_PROVIDER], [`${GOOGLE_AI_ULTRA_PROVIDER}/start`, { method: 'POST', body: '{"version":0}' }]]) {
    const refused = await ask(`subscriptions/${path}`, init);
    assert.equal(refused.status, 404, path);
    assert.equal(refused.data.error, 'subscription_not_configured', path);
  }
  assert.equal((await ask('subscriptions/anthropic')).status, 200, 'Claude, in the same file, is as it was');
  const { models } = (await ask('models')).data;
  assert.ok(models.length > 0);
  assert.deepEqual(models.filter(model => model.id.startsWith('google-ai-ultra/')), []);
});

// An install that signed in while the client was in the code, then runs without one: its saved grant is kept, unread.
test('with no OAuth client set, a sign-in saved before is left as it is: the plan reads as not set up, Claude still works, and the client brings it back', async t => {
  const google = googleStandIn(t);
  const dir = await privateDir('omakase-google-ai-ultra-saved-');
  const file = join(dir, 'subscriptions.json');
  const claudeSubscription = { file, vaultKey: VAULT_KEY, environment: 'test' };
  const { subscriptions: { [GOOGLE_AI_ULTRA_PROVIDER]: before } } = productionModels({ claudeSubscription, ...CLIENT_SETTINGS });
  const started = await before.start((await before.status()).version);
  const link = new URL(started.data.authorizationUrl);
  google.expectedNonce = link.searchParams.get('nonce');
  const code = `${GOOGLE_AI_ULTRA_OAUTH.redirectUri}?state=${link.searchParams.get('state')}&code=4%2F0A-saved-code`;
  assert.equal((await before.finish({ id: started.data.pending.id, code }, started.data.version)).data.connected, true);
  const saved = await readFile(file, 'utf8');
  assert.match(saved, /google-ai-ultra/, 'the grant is in the file');

  const server = await createServer(
    { storePath: join(dir, 'state.sqlite'), sidecarToken: 'synthetic-sidecar-token-123', railsToken: 'different-rails-token', claudeSubscription },
    { authorize: async scope => ({ ...scope, allowed: true, cwd: dir }), invoke: async () => ({ status: 'done', result: {} }) },
  );
  t.after(() => server.close());
  assert.equal(server.readiness().ready, true);
  const { port } = await server.listen(0);
  const headers = { authorization: 'Bearer synthetic-sidecar-token-123' };
  const get = async path => { const response = await fetch(`http://127.0.0.1:${port}/v1/${path}`, { headers }); return { status: response.status, data: await response.json() }; };
  assert.deepEqual(await get(`subscriptions/${GOOGLE_AI_ULTRA_PROVIDER}`), { status: 404, data: { error: 'subscription_not_configured' } });
  assert.equal((await get('subscriptions/anthropic')).status, 200);
  const models = await get('models');
  assert.equal(models.status, 200);
  assert.deepEqual(models.data.signedIn, [], 'the saved sign-in is not counted');
  assert.equal(await readFile(file, 'utf8'), saved, 'the saved sign-in is untouched');

  const { subscriptions: { [GOOGLE_AI_ULTRA_PROVIDER]: after } } = productionModels({ claudeSubscription, ...CLIENT_SETTINGS });
  assert.equal((await after.status()).connected, true, 'with the client set again, nobody signs in again');
});

// The deploy that takes the client away may land on an agent of one of the plan's models, with a run still going.
test('with no OAuth client set, a sidecar with threads on the plan\'s models still starts: they can be read, and a new message says the model is not here', async t => {
  const google = googleStandIn(t);
  const dir = await privateDir('omakase-google-ai-ultra-thread-');
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const config = { storePath: join(dir, 'state.sqlite'), claudeSubscription: { file: join(dir, 'subscriptions.json'), vaultKey: VAULT_KEY, environment: 'test' } };
  const rails = { authorize: async requested => ({ ...requested, allowed: true, cwd: dir }), invoke: async () => ({ status: 'done', result: {} }) };
  const neon = definition({ model: 'google-ai-ultra/gemini-4-neon' });

  const before = await createRuntime({ ...config, ...CLIENT_SETTINGS }, rails);
  t.after(() => before.close());
  const plan = before.subscriptions[GOOGLE_AI_ULTRA_PROVIDER];
  const started = await plan.start((await plan.status()).version);
  const link = new URL(started.data.authorizationUrl);
  google.expectedNonce = link.searchParams.get('nonce');
  await plan.finish({ id: started.data.pending.id, code: `${GOOGLE_AI_ULTRA_OAUTH.redirectUri}?state=${link.searchParams.get('state')}&code=4%2F0A-thread-code` }, started.data.version);
  const { id: quiet } = await before.create({ ...scope, requestId: 'quiet' });
  const { id: busy } = await before.create({ ...scope, requestId: 'busy' });
  const said = await before.submit(quiet, { ...scope, requestId: 'hello', content: 'Say hi', definition: neon });
  assert.equal((await (await before.harness.submission(said.id, ctx)).wait(ctx)).status, 'done');
  google.hang = true;
  const sent = google.interactions.length;
  await before.submit(busy, { ...scope, requestId: 'long', content: 'Take your time', definition: neon });
  await waitFor(() => google.interactions.length > sent, 5000, 'the busy thread never reached the model', 10);
  await before.close();

  const after = await createRuntime(config, rails);
  t.after(() => after.close());
  assert.equal(after.subscriptions[GOOGLE_AI_ULTRA_PROVIDER], undefined);
  assert.match(JSON.stringify(await after.entries(quiet, scope)), /Hello from Neon/);
  await waitFor(async () => (await after.snapshot(busy, scope)).status !== 'running', 10_000, 'the run under way never ended', 20);
  const { status, failure } = await after.snapshot(busy, scope);
  assert.deepEqual({ status, reason: failure?.reason }, { status: 'error', reason: 'no_model' });
  assert.equal(google.interactions.length, sent + 1, 'nothing more is sent to Google');
  await assert.rejects(after.submit(quiet, { ...scope, requestId: 'again', content: 'Still there?', definition: neon }), error => error.status === 422 && error.category === 'model_unavailable');
});

test('the OAuth client is both settings or neither', () => {
  assert.equal(googleAiUltraClient(undefined, undefined), undefined);
  assert.equal(googleAiUltraClient('', ''), undefined);
  assert.deepEqual(googleAiUltraClient(CLIENT.clientId, CLIENT.clientSecret), { ...CLIENT });
  for (const [googleAiUltraClientId, googleAiUltraClientSecret] of [[CLIENT.clientId, ''], [undefined, CLIENT.clientSecret]]) {
    assert.throws(() => productionModels({ anthropicApiKey: 'synthetic-key', googleAiUltraClientId, googleAiUltraClientSecret }),
      error => error.message === 'google_ai_ultra_client_incomplete');
  }
});

// The sidecar itself, started as bin/agent starts it: node server.mjs with the settings in its environment.
async function sidecar(t, client) {
  const dir = await privateDir('ultra-env-');
  const socketPath = join(dir, 'agent.sock');
  const child = spawnGroup(t, process.execPath, [new URL('../server.mjs', import.meta.url).pathname], { stdio: ['ignore', 'pipe', 'pipe'],
    env: { PATH: process.env.PATH, HOME: dir, AGENT_STORE: join(dir, 'state.sqlite'), AGENT_SOCKET: socketPath, SIDECAR_TOKEN: 'synthetic-sidecar-token-123',
      RAILS_TOKEN: 'different-rails-token', RAILS_URL: 'http://127.0.0.1:9', SUBSCRIPTION_VAULT_KEY: VAULT_KEY, SUBSCRIPTION_VAULT_SCOPE: 'test',
      CLAUDE_SUBSCRIPTION_FILE: join(dir, 'subscriptions.json'), ...client } });
  let stderr = '';
  child.stderr.on('data', data => { stderr += data; });
  const said = await Promise.race([once(child.stdout, 'data').then(([data]) => String(data)), once(child, 'close').then(() => '')]);
  const ask = async (method, path, payload) => {
    const sent = request({ socketPath, method, path, headers: { authorization: 'Bearer synthetic-sidecar-token-123', 'content-type': 'application/json' } });
    sent.end(payload && JSON.stringify(payload));
    const [response] = await once(sent, 'response');
    const chunks = [];
    for await (const chunk of response) chunks.push(chunk);
    return { status: response.statusCode, data: JSON.parse(Buffer.concat(chunks).toString()) };
  };
  return { said, ask, stderr: () => stderr };
}

test('the sidecar reads its client from GOOGLE_AI_ULTRA_CLIENT_ID and _SECRET, and signs in with it', async t => {
  const { said, ask, stderr } = await sidecar(t, { GOOGLE_AI_ULTRA_CLIENT_ID: CLIENT.clientId, GOOGLE_AI_ULTRA_CLIENT_SECRET: CLIENT.clientSecret });
  assert.match(said, /"ready"/, stderr());
  const { data: { version } } = await ask('GET', `/v1/subscriptions/${GOOGLE_AI_ULTRA_PROVIDER}`);
  const started = await ask('POST', `/v1/subscriptions/${GOOGLE_AI_ULTRA_PROVIDER}/start`, { version });
  assert.equal(started.status, 200);
  assert.equal(new URL(started.data.authorizationUrl).searchParams.get('client_id'), CLIENT.clientId);
});

test('with one of the two settings the sidecar is not ready, and /up says it is this pair', async t => {
  const { said, ask, stderr } = await sidecar(t, { GOOGLE_AI_ULTRA_CLIENT_SECRET: CLIENT.clientSecret });
  assert.match(said, /"not_ready"/, stderr());
  assert.deepEqual(await ask('GET', '/up'), { status: 503, data: { ready: false, reason: 'google_ai_ultra_client_incomplete' } });
});

test('no sidecar file holds a Google OAuth client', async () => {
  const folder = new URL('../', import.meta.url);
  const files = (await readdir(folder)).filter(name => name.endsWith('.mjs'));
  assert.ok(files.includes('google-ai-ultra-oauth.mjs'));
  for (const name of files) {
    const held = /GOCSPX-|\d-[a-z0-9]{20,}\.apps\.googleusercontent\.com/.test(await readFile(new URL(name, folder), 'utf8'));
    assert.equal(held, false, `${name} holds a Google OAuth client id or secret`);
  }
});
