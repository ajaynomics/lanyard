import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { createServer } from '../server.mjs';
import { logOnFailure, spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';

const SIDECAR_TOKEN = 'sidecar-token-0123456789';
const INITIAL_IMAGE = 'registry.example/acme/durable-assistants-agent:v1';
const NEW_IMAGE = 'registry.example/acme/durable-assistants-agent:v2';

function spritesEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => {
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  });
}

async function setup(t, responses = [message(call('bash', { command: 'true' }), { stopReason: 'toolUse' }), message('ok')]) {
  const root = await privateDir('omakase-computer-rebase-');
  const api = await spritesStandIn(root, { image: INITIAL_IMAGE });
  api.approve(NEW_IMAGE);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-computer-rebase-bot-');
  const rails = railsStandIn();
  const app = await createServer({
    storePath: join(cwd, 'state.sqlite'),
    sidecarToken: SIDECAR_TOKEN,
    railsToken: 'rails-token-0123456789',
    sprites: { token: api.token, image: api.image },
  }, {
    ...scriptedProvider(responses),
    authorize: async scope => ({ actorId: scope.actorId, workspaceId: scope.workspaceId, allowed: true, cwd }),
    invoke: rails.invoke,
    onComputerLog: logOnFailure(t),
  });
  const { port } = await app.listen(0);
  t.after(async () => { await app.close(); await api.close(); });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await app.runtime.create({ ...scope, requestId: 'create' });
  return { api, app, port, id, scope, name: `ss-b6-c${id}` };
}

async function callComputer(port, id, { method = 'GET', query = 'actorId=alice&workspaceId=one&computer=ss-b6', path = '', body, token = SIDECAR_TOKEN } = {}) {
  const url = `http://127.0.0.1:${port}/v1/conversations/${id}/computer${path}${query ? `?${query}` : ''}`;
  const response = await fetch(url, {
    method,
    headers: {
      ...(token ? { authorization: `Bearer ${token}` } : {}),
      ...(body !== undefined ? { 'content-type': 'application/json' } : {}),
    },
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  });
  return { status: response.status, body: await response.json() };
}

async function createSpriteForConversation(f) {
  const ctx = (await import('@earendil-works/chord/context')).BACKGROUND_CONTEXT;
  const sub = await f.app.runtime.submit(f.id, {
    ...f.scope,
    requestId: 'make-sprite',
    content: 'hi',
    definition: definition({ computer: { provider: 'sprites', name: 'ss-b6' } }),
  });
  assert.equal((await (await f.app.runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
}

test('GET /v1/conversations/:id/computer returns state and lastActiveAt beside waking and image without waking', async t => {
  const f = await setup(t);

  assert.deepEqual(await callComputer(f.port, f.id), {
    status: 200,
    body: { waking: null, state: 'missing', image: null, lastActiveAt: null },
  });

  await createSpriteForConversation(f);
  const stamp = '2026-12-12T10:15:30Z';
  f.api.sprites.get(f.name).last_active_at = stamp;

  assert.deepEqual(await callComputer(f.port, f.id), {
    status: 200,
    body: { waking: null, state: 'running', image: INITIAL_IMAGE, lastActiveAt: stamp },
  });

  await f.api.stop(f.name);
  const beforeStarts = f.api.log.filter(line => line.endsWith('/start')).length;
  assert.deepEqual(await callComputer(f.port, f.id), {
    status: 200,
    body: { waking: null, state: 'stopped', image: INITIAL_IMAGE, lastActiveAt: stamp },
  });

  await f.api.cold(f.name);
  f.api.sprites.get(f.name).last_active_at = undefined;
  assert.deepEqual(await callComputer(f.port, f.id), {
    status: 200,
    body: { waking: 'cold', state: 'cold', image: INITIAL_IMAGE, lastActiveAt: null },
  });
  assert.equal(f.api.log.filter(line => line.endsWith('/start')).length, beforeStarts, 'lookup never wakes');
});

test('POST /v1/conversations/:id/computer/rebase on a stopped Sprite calls only state lookup + rebase and leaves it stopped', async t => {
  const f = await setup(t);
  await createSpriteForConversation(f);
  await f.api.stop(f.name);
  const startIndex = f.api.log.length;

  const reply = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });

  assert.equal(reply.status, 200, JSON.stringify(reply));
  assert.deepEqual(reply.body, { image: NEW_IMAGE, state: 'stopped' });
  assert.equal(f.api.sprites.get(f.name).state, 'stopped');
  assert.equal(f.api.sprites.get(f.name).image, NEW_IMAGE);

  const delta = f.api.log.slice(startIndex);
  assert.deepEqual(delta, [
    `GET /v1/sprites/${f.name}`,
    'GET /v1/images/digest',
    `POST /v1/sprites/${f.name}/rebase`,
  ]);
  assert.equal(delta.some(line => line.startsWith('DELETE ') || line === 'POST /v1/sprites'), false);
});

test('POST /v1/conversations/:id/computer/rebase on a running Sprite runs stop, rebase, start in order and never deletes', async t => {
  const f = await setup(t);
  await createSpriteForConversation(f);
  const startIndex = f.api.log.length;

  const reply = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });

  assert.equal(reply.status, 200, JSON.stringify(reply));
  assert.deepEqual(reply.body, { image: NEW_IMAGE, state: 'running' });
  assert.equal(f.api.sprites.get(f.name).state, 'running');
  assert.equal(f.api.sprites.get(f.name).image, NEW_IMAGE);

  const delta = f.api.log.slice(startIndex);
  assert.deepEqual(delta, [
    `GET /v1/sprites/${f.name}`,
    'GET /v1/images/digest',
    `POST /v1/sprites/${f.name}/stop`,
    `POST /v1/sprites/${f.name}/rebase`,
    `POST /v1/sprites/${f.name}/start`,
  ]);
  assert.equal(delta.some(line => line.startsWith('DELETE ') || line === 'POST /v1/sprites'), false);
});

test('POST /v1/conversations/:id/computer/rebase errors loudly on 500 rebase_failed, cold, missing, and bad input without deleting', async t => {
  const f = await setup(t);

  // Missing Sprite
  const missing = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });
  assert.equal(missing.status, 404);
  assert.equal(missing.body.error, 'not_found');

  // Auth, scope, and validation errors
  assert.equal((await callComputer(f.port, f.id, {
    method: 'POST', query: '', path: '/rebase', token: null, body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  })).status, 401);
  assert.equal((await callComputer(f.port, f.id, {
    method: 'POST', query: '', path: '/rebase', body: { actorId: 'mallory', workspaceId: 'one', computer: 'ss-b6', image: NEW_IMAGE },
  })).status, 404);
  assert.equal((await callComputer(f.port, f.id, {
    method: 'POST', query: '', path: '/rebase', body: { ...f.scope, computer: 'Bad', image: NEW_IMAGE },
  })).status, 422);
  assert.equal((await callComputer(f.port, f.id, {
    method: 'POST', query: '', path: '/rebase', body: { ...f.scope, computer: 'ss-b6', image: '' },
  })).status, 422);

  await createSpriteForConversation(f);

  // Cold Sprite is skipped cleanly with 409 without waking or deleting
  await f.api.cold(f.name);
  const coldStartIndex = f.api.log.length;
  const coldReply = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });
  assert.equal(coldReply.status, 409);
  assert.equal(coldReply.body.error, 'sprite_not_rebaseable');
  assert.deepEqual(f.api.log.slice(coldStartIndex), [`GET /v1/sprites/${f.name}`]);

  // 500 rebase_failed on running Sprite stops, fails loudly on rebase, does not start or delete
  await f.api.stop(f.name);
  await fetch(`${f.api.url}/v1/sprites/${f.name}/start`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${f.api.token}` },
  });
  f.api.failRebase = name => name === f.name;
  const failIndex = f.api.log.length;
  const failed = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });
  assert.equal(failed.status, 502, JSON.stringify(failed));
  assert.equal(failed.body.error, 'sprite_rebase_failed');
  assert.match(failed.body.message, /500 rebase_failed/);
  assert.match(failed.body.message, /run rebase again/);
  assert.deepEqual(f.api.log.slice(failIndex), [
    `GET /v1/sprites/${f.name}`,
    'GET /v1/images/digest',
    `POST /v1/sprites/${f.name}/stop`,
    `POST /v1/sprites/${f.name}/rebase`,
  ]);
  assert.equal(f.api.log.some(line => line.startsWith('DELETE ')), false);
  assert.equal(f.api.log.filter(line => line === 'POST /v1/sprites').length, 1);
});

test('POST /v1/conversations/:id/computer/rebase closes the open connection before /stop and returns 502 without rebasing when /stop fails', async t => {
  const f = await setup(t);
  await createSpriteForConversation(f);
  assert.equal(f.api.connections(), 1, 'expected open bridge connection before rebase');
  f.api.failStop = name => name === f.name;
  const idx = f.api.log.length;

  const reply = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });

  assert.equal(reply.status, 502, JSON.stringify(reply));
  assert.equal(reply.body.error, 'sprite_rebase_failed');
  assert.match(reply.body.message, /500 stop_failed/);
  assert.deepEqual(f.api.log.slice(idx), [
    `GET /v1/sprites/${f.name}`,
    'GET /v1/images/digest',
    `POST /v1/sprites/${f.name}/stop`,
  ]);
  assert.equal(f.api.sprites.get(f.name).state, 'running');
  assert.equal(f.api.sprites.get(f.name).image, INITIAL_IMAGE);
  await waitFor(() => f.api.connections() === 0, 2000, 'open connection was not closed before /stop', 25);
});

test('POST /v1/conversations/:id/computer/rebase returns 502 and leaves the Sprite stopped when /start fails after rebase', async t => {
  const f = await setup(t);
  await createSpriteForConversation(f);
  f.api.failStart = name => name === f.name;
  const idx = f.api.log.length;

  const reply = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });

  assert.equal(reply.status, 502, JSON.stringify(reply));
  assert.equal(reply.body.error, 'sprite_rebase_failed');
  assert.match(reply.body.message, /500 start_failed/);
  assert.deepEqual(f.api.log.slice(idx), [
    `GET /v1/sprites/${f.name}`,
    'GET /v1/images/digest',
    `POST /v1/sprites/${f.name}/stop`,
    `POST /v1/sprites/${f.name}/rebase`,
    `POST /v1/sprites/${f.name}/start`,
  ]);
  assert.equal(f.api.sprites.get(f.name).state, 'stopped');
  assert.equal(f.api.sprites.get(f.name).image, NEW_IMAGE);
});

test('POST /v1/conversations/:id/computer/rebase pre-checks pulled image before /stop and leaves running and stopped Sprites untouched on 409 image_not_pulled', async t => {
  const f = await setup(t);
  await createSpriteForConversation(f);
  f.api.unapprove(NEW_IMAGE);
  const runIdx = f.api.log.length;

  const runningReply = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });

  assert.equal(runningReply.status, 409, JSON.stringify(runningReply));
  assert.equal(runningReply.body.error, 'image_not_pulled');
  assert.deepEqual(f.api.log.slice(runIdx), [
    `GET /v1/sprites/${f.name}`,
    'GET /v1/images/digest',
  ]);
  assert.equal(f.api.sprites.get(f.name).state, 'running');
  assert.equal(f.api.sprites.get(f.name).image, INITIAL_IMAGE);
  assert.equal(f.api.connections(), 1, 'open bridge connection stays alive when pre-check fails');

  await f.api.stop(f.name);
  const stopIdx = f.api.log.length;
  const stoppedReply = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });

  assert.equal(stoppedReply.status, 409, JSON.stringify(stoppedReply));
  assert.equal(stoppedReply.body.error, 'image_not_pulled');
  assert.deepEqual(f.api.log.slice(stopIdx), [
    `GET /v1/sprites/${f.name}`,
    'GET /v1/images/digest',
  ]);
  assert.equal(f.api.sprites.get(f.name).state, 'stopped');
  assert.equal(f.api.sprites.get(f.name).image, INITIAL_IMAGE);
});

test('POST /v1/conversations/:id/computer/rebase on a running Sprite restarts it on its old image after non-500 rebase failure', async t => {
  const f = await setup(t);
  await createSpriteForConversation(f);

  f.api.failRebaseWith = () => ({ status: 409, body: { error: 'image_not_pulled', message: 'image evicted' } });
  const pullIdx = f.api.log.length;
  const evicted = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });

  assert.equal(evicted.status, 409, JSON.stringify(evicted));
  assert.equal(evicted.body.error, 'image_not_pulled');
  assert.deepEqual(f.api.log.slice(pullIdx), [
    `GET /v1/sprites/${f.name}`,
    'GET /v1/images/digest',
    `POST /v1/sprites/${f.name}/stop`,
    `POST /v1/sprites/${f.name}/rebase`,
    `POST /v1/sprites/${f.name}/start`,
  ]);
  assert.equal(f.api.sprites.get(f.name).state, 'running');
  assert.equal(f.api.sprites.get(f.name).image, INITIAL_IMAGE);

  f.api.failRebaseWith = () => ({ status: 403, body: { error: 'image_not_allowed', message: 'blocked by policy' } });
  const forbiddenIdx = f.api.log.length;
  const forbidden = await callComputer(f.port, f.id, {
    method: 'POST',
    query: '',
    path: '/rebase',
    body: { ...f.scope, computer: 'ss-b6', image: NEW_IMAGE },
  });

  assert.equal(forbidden.status, 502, JSON.stringify(forbidden));
  assert.equal(forbidden.body.error, 'sprite_rebase_failed');
  assert.match(forbidden.body.message, /403 image_not_allowed/);
  assert.deepEqual(f.api.log.slice(forbiddenIdx), [
    `GET /v1/sprites/${f.name}`,
    'GET /v1/images/digest',
    `POST /v1/sprites/${f.name}/stop`,
    `POST /v1/sprites/${f.name}/rebase`,
    `POST /v1/sprites/${f.name}/start`,
  ]);
  assert.equal(f.api.sprites.get(f.name).state, 'running');
  assert.equal(f.api.sprites.get(f.name).image, INITIAL_IMAGE);
});
