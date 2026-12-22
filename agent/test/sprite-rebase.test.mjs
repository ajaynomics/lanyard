import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const dir = dirname(fileURLToPath(import.meta.url));
const bridgePath = join(dir, '..', 'sprites-bridge.mjs');
const secretToken = 'synthetic-sprites-token-never-print';

async function withFakeSprited(handler, run) {
  const requests = [];
  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const rawBody = Buffer.concat(chunks).toString('utf8');
    let json = null;
    if (rawBody) {
      try { json = JSON.parse(rawBody); } catch { json = null; }
    }
    const entry = {
      method: req.method,
      url: req.url,
      headers: req.headers,
      body: rawBody,
      json,
    };
    requests.push(entry);
    await handler(entry, res);
  });

  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const baseUrl = `http://127.0.0.1:${port}`;
  try {
    return await run({ baseUrl, requests });
  } finally {
    await new Promise(resolve => server.close(resolve));
  }
}

function runBridge(args, envOverrides = {}) {
  return new Promise((resolve, reject) => {
    const env = {
      ...process.env,
      SPRITES_TOKEN: secretToken,
      SPRITES_IMAGE: 'registry.example/acme/durable-assistants-agent:v1',
      ...envOverrides,
    };
    const child = spawn(process.execPath, [bridgePath, ...args], {
      env,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', chunk => { stdout += chunk; });
    child.stderr.on('data', chunk => { stderr += chunk; });
    child.on('error', reject);
    child.on('close', (code, signal) => resolve({ code, signal, stdout, stderr }));
  });
}

test('rebase calls only POST /v1/sprites/{name}/rebase with SPRITES_IMAGE and keeps stopped sprite intact', async () => {
  let spriteState = 'stopped';
  await withFakeSprited((req, res) => {
    if (req.method === 'POST' && req.url === '/v1/sprites/alice-1/rebase') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({
        name: 'alice-1',
        state: spriteState,
        image: req.json?.image,
        image_digest: 'sha256:deadbeef1234',
      }));
      return;
    }
    res.writeHead(500, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ code: 'unexpected_route', message: `${req.method} ${req.url}` }));
  }, async ({ baseUrl, requests }) => {
    const result = await runBridge(['alice-1', 'rebase'], {
      SPRITES_URL: baseUrl,
      SPRITES_IMAGE: 'registry.example/acme/durable-assistants-agent:2026-12-12',
    });

    assert.equal(result.code, 0, `expected exit 0, got ${result.code}; stderr=${result.stderr}`);
    assert.equal(spriteState, 'stopped');
    assert.equal(requests.length, 1);
    assert.equal(requests[0].method, 'POST');
    assert.equal(requests[0].url, '/v1/sprites/alice-1/rebase');
    assert.equal(requests[0].headers.authorization, `Bearer ${secretToken}`);
    assert.equal(requests[0].headers['content-type'], 'application/json');
    assert.deepEqual(requests[0].json, { image: 'registry.example/acme/durable-assistants-agent:2026-12-12' });
    assert.match(result.stdout, /^rebased onto registry\.example\/acme\/durable-assistants-agent:2026-12-12 \(sha256:deadbeef1234\), its files kept\n$/);
    assert.equal(result.stderr, '');
  });
});

test('rebase takes the image from SPRITES_IMAGE and fails locally when SPRITES_IMAGE is missing', async () => {
  await withFakeSprited((req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({
      name: 'bob-2',
      state: 'stopped',
      image: req.json?.image,
    }));
  }, async ({ baseUrl, requests }) => {
    const customImage = 'registry.example/custom/agent:sha-9999';
    const ok = await runBridge(['bob-2', 'rebase'], {
      SPRITES_URL: baseUrl,
      SPRITES_IMAGE: customImage,
    });
    assert.equal(ok.code, 0, `stderr=${ok.stderr}`);
    assert.equal(requests.length, 1);
    assert.deepEqual(requests[0].json, { image: customImage });
    assert.match(ok.stdout, /^rebased onto registry\.example\/custom\/agent:sha-9999, its files kept\n$/);

    const missing = await runBridge(['bob-2', 'rebase'], {
      SPRITES_URL: baseUrl,
      SPRITES_IMAGE: '',
    });
    assert.equal(missing.code, 1);
    assert.match(missing.stderr, /SPRITES_IMAGE is not set/);
    assert.equal(requests.length, 1, 'missing SPRITES_IMAGE must not send any HTTP requests');
  });
});

test('500 rebase_failed throws loudly, never leaks SPRITES_TOKEN, and never deletes or remakes', async () => {
  let deleted = false;
  let recreated = false;
  await withFakeSprited((req, res) => {
    if (req.method === 'DELETE') deleted = true;
    if (req.method === 'POST' && req.url === '/v1/sprites') recreated = true;
    if (req.method === 'POST' && req.url === '/v1/sprites/carol-3/rebase') {
      res.writeHead(500, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({
        error: 'rebase_failed',
        message: 'rootfs swap interrupted mid-rename',
      }));
      return;
    }
    res.writeHead(500, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'unexpected_route' }));
  }, async ({ baseUrl, requests }) => {
    const result = await runBridge(['carol-3', 'rebase'], { SPRITES_URL: baseUrl });

    assert.equal(result.code, 1);
    assert.equal(deleted, false);
    assert.equal(recreated, false);
    assert.equal(requests.length, 1);
    assert.equal(requests[0].method, 'POST');
    assert.equal(requests[0].url, '/v1/sprites/carol-3/rebase');
    assert.equal(result.stdout, '');
    assert.equal(result.stderr.includes(secretToken), false);
    assert.match(
      result.stderr,
      /sprites-bridge: rebasing the sprite failed \(500 rebase_failed\): rootfs swap interrupted mid-rename; it will not start until rebased: run rebase again/,
    );
  });
});

for (const failure of [
  { status: 409, exitCode: 1, body: { error: 'sprite_running', message: 'stop the sprite first' } },
  { status: 409, exitCode: 6, body: { error: 'image_not_pulled', message: 'pull image before rebasing' } },
  { status: 404, exitCode: 1, body: { code: 'not_found', message: 'no such sprite' } },
]) {
  test(`rebase fails loudly on ${failure.status} ${failure.body.error ?? failure.body.code} using only the rebase route`, async () => {
    await withFakeSprited((req, res) => {
      if (req.method === 'POST' && req.url === '/v1/sprites/dave-4/rebase') {
        res.writeHead(failure.status, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(failure.body));
        return;
      }
      res.writeHead(500, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'unexpected_route' }));
    }, async ({ baseUrl, requests }) => {
      const result = await runBridge(['dave-4', 'rebase'], { SPRITES_URL: baseUrl });
      const errCode = failure.body.error ?? failure.body.code;

      assert.equal(result.code, failure.exitCode);
      assert.equal(requests.length, 1);
      assert.equal(requests[0].method, 'POST');
      assert.equal(requests[0].url, '/v1/sprites/dave-4/rebase');
      assert.equal(result.stdout, '');
      assert.ok(result.stderr.includes(`rebasing the sprite failed (${failure.status} ${errCode}): ${failure.body.message}`));
    });
  });
}

for (const badArgs of [
  ['eve-5', 'rebase', '--size', '2,2048,8192'],
  ['eve-5', 'rebase', '--idle-stop'],
  ['eve-5', 'rebase', '--existing'],
  ['eve-5', 'rebase', '--woken'],
  ['eve-5', 'rebase', 'extra'],
]) {
  test(`rebase rejects invalid CLI arguments (${badArgs.slice(2).join(' ')}) without hitting sprited`, async () => {
    await withFakeSprited((_req, res) => {
      res.writeHead(500);
      res.end();
    }, async ({ baseUrl, requests }) => {
      const result = await runBridge(badArgs, { SPRITES_URL: baseUrl });
      assert.equal(result.code, 1);
      assert.equal(requests.length, 0);
      assert.match(result.stderr, /^sprites-bridge: usage:/);
    });
  });
}

test('stop and start fail loudly on non-2xx responses without leaking SPRITES_TOKEN', async () => {
  await withFakeSprited((req, res) => {
    if (req.method === 'POST' && req.url === '/v1/sprites/frank-6/stop') {
      res.writeHead(500, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'stop_failed', message: 'stop refused' }));
      return;
    }
    if (req.method === 'POST' && req.url === '/v1/sprites/frank-6/start') {
      res.writeHead(500, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'start_failed', message: 'start refused' }));
      return;
    }
    res.writeHead(500, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'unexpected_route' }));
  }, async ({ baseUrl }) => {
    const stopped = await runBridge(['frank-6', 'stop'], { SPRITES_URL: baseUrl });
    assert.equal(stopped.code, 1);
    assert.equal(stopped.stdout, '');
    assert.equal(stopped.stderr.includes(secretToken), false);
    assert.match(stopped.stderr, /stopping the sprite failed \(500 stop_failed\): stop refused/);

    const started = await runBridge(['frank-6', 'start'], { SPRITES_URL: baseUrl });
    assert.equal(started.code, 1);
    assert.equal(started.stdout, '');
    assert.equal(started.stderr.includes(secretToken), false);
    assert.match(started.stderr, /starting the sprite failed \(500 start_failed\): start refused/);
  });
});

test('image-pulled exits 0 when cached, exits 6 on 404 image_not_found, and exits 1 on 500 without leaking SPRITES_TOKEN', async () => {
  let replyStatus = 200;
  let replyBody = { image: 'registry.example/acme/durable-assistants-agent:v2', digest: 'sha256:abc' };
  await withFakeSprited((req, res) => {
    res.writeHead(replyStatus, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(replyBody));
  }, async ({ baseUrl, requests }) => {
    const img = 'registry.example/acme/durable-assistants-agent:v2';
    const ok = await runBridge(['grace-7', 'image-pulled'], { SPRITES_URL: baseUrl, SPRITES_IMAGE: img });
    assert.equal(ok.code, 0, ok.stderr);
    assert.equal(requests[0].method, 'GET');
    assert.equal(requests[0].url, `/v1/images/digest?image=${encodeURIComponent(img)}`);
    assert.equal(requests[0].headers.authorization, `Bearer ${secretToken}`);

    replyStatus = 404;
    replyBody = { error: 'image_not_found', message: `image ${img} not cached` };
    const missing = await runBridge(['grace-7', 'image-pulled'], { SPRITES_URL: baseUrl, SPRITES_IMAGE: img });
    assert.equal(missing.code, 6, missing.stderr);
    assert.equal(missing.stderr.includes(secretToken), false);
    assert.match(missing.stderr, /checking the sprite image failed \(404 image_not_found\)/);

    replyStatus = 500;
    replyBody = { error: 'internal', message: 'boom' };
    const failed = await runBridge(['grace-7', 'image-pulled'], { SPRITES_URL: baseUrl, SPRITES_IMAGE: img });
    assert.equal(failed.code, 1, failed.stderr);
    assert.equal(failed.stderr.includes(secretToken), false);
    assert.match(failed.stderr, /checking the sprite image failed \(500 internal\): boom/);
  });
});
