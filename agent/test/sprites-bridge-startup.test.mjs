// #1056: sprites-bridge.mjs must never die at start with an uncaught exception
// and Node's version footer. Platform fetch failures in any mode exit 1 on one
// `sprites-bridge:` line; a relay socket reset right after TCP connect during
// renewKey is caught rather than crashing with uncaught ECONNRESET; and wake
// drains its stdout lines before exiting.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { connect, createServer as createTcpServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const bridge = fileURLToPath(new URL('../sprites-bridge.mjs', import.meta.url));
const localOnly = fileURLToPath(new URL('./local-only.mjs', import.meta.url));
const NODE_FOOTER = /^Node\.js v\d+\.\d+\.\d+$/m;

async function start(t, server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); }));
  return server.address().port;
}

function runBridge(args, env, { stdout = 'pipe' } = {}) {
  const child = spawn(process.execPath, ['--import', localOnly, bridge, ...args, '--boot-ms', '10000'], {
    env: { SPRITES_TOKEN: 'synthetic-token', SPRITES_IMAGE: 'registry.example.test/agent:test', ...env },
    stdio: ['ignore', stdout, 'pipe'], timeout: 10000
  });
  let out = '', err = '';
  if (stdout === 'pipe') child.stdout.setEncoding('utf8').on('data', chunk => { out += chunk; });
  child.stderr.setEncoding('utf8').on('data', chunk => { err += chunk; });
  return once(child, 'close').then(([code, signal]) => ({ code, signal, stdout: out, stderr: err }));
}

test('a platform API reset at start fails cleanly on one sprites-bridge line with no Node crash footer in every mode', async t => {
  const port = await start(t, createServer(request => request.socket.destroy()));
  const env = { SPRITES_URL: `http://127.0.0.1:${port}` };

  for (const args of [['sb-s1', 'wake'], ['sb-s1', 'state'], ['sb-s1', 'destroy'], ['sb-s1', 'remake'], ['sb-s1', 'screen'], ['sb-s1', 'command'], ['sb-s1', 'browser'], ['sb-s1', 'desk']]) {
    const result = await runBridge(args, env);
    assert.equal(result.code, 1, `${args.join(' ')} exited ${result.code}`);
    assert.equal(result.signal, null);
    assert.doesNotMatch(result.stderr, NODE_FOOTER, `${args.join(' ')} crashed with Node footer:\n${result.stderr}`);
    assert.match(result.stderr, /^sprites-bridge: .*fetch failed/, `${args.join(' ')} stderr:\n${result.stderr}`);
  }
});

test('a relay that resets immediately on TCP connect during wake key-check does not crash the bridge', async t => {
  let state = 'stopped', batches = 0;
  const relayPort = await start(t, createTcpServer(socket => {
    socket.on('error', () => {});
    socket.resetAndDestroy();
  }));
  const apiPort = await start(t, createServer((request, response) => {
    response.setHeader('Content-Type', 'application/json');
    if (request.method === 'POST' && request.url.endsWith('/start')) { state = 'running'; return void response.end(JSON.stringify({ state })); }
    if (request.method === 'POST' && request.url.endsWith('/files:batch')) { batches += 1; return void response.end(JSON.stringify({ ok: true })); }
    if (request.url.endsWith('/health')) return void response.end(JSON.stringify({ entrypoint: state }));
    response.end(JSON.stringify({ name: 'sb-s2', state, ip: '127.0.0.1', port: relayPort, image: 'registry.example.test/agent:test' }));
  }));

  const result = await runBridge(['sb-s2', 'wake'], { SPRITES_URL: `http://127.0.0.1:${apiPort}` });
  assert.equal(result.code, 0, `wake crashed:\n${result.stderr}`);
  assert.equal(result.signal, null);
  assert.doesNotMatch(result.stderr, NODE_FOOTER);
  assert.equal(batches, 0, 'a reset is a failed connection, never a key refusal');
  assert.equal(result.stdout, 'woke\nregistry.example.test/agent:test\n');
});

test('wake drains its stdout lines to a blocked pipe before exiting', async t => {
  let state = 'stopped';
  const { promise: relayClosed, resolve: markRelayClosed } = Promise.withResolvers();
  const relayPort = await start(t, createTcpServer(socket => {
    socket.on('error', () => {});
    socket.once('close', markRelayClosed);
    socket.once('data', () => socket.end('PI-ENV 1\n'));
  }));
  const apiPort = await start(t, createServer((request, response) => {
    response.setHeader('Content-Type', 'application/json');
    if (request.method === 'POST' && request.url.endsWith('/start')) { state = 'running'; return void response.end(JSON.stringify({ state })); }
    if (request.url.endsWith('/health')) return void response.end(JSON.stringify({ entrypoint: state }));
    response.end(JSON.stringify({ name: 'sb-s3', state, ip: '127.0.0.1', port: relayPort, image: 'registry.example.test/agent:test' }));
  }));

  const dir = await mkdtemp(join(tmpdir(), 'wake-out-'));
  const sockPath = join(dir, 'stdout');
  const server = createTcpServer({ pauseOnConnect: true }).listen(sockPath);
  await once(server, 'listening');
  const connected = once(server, 'connection');
  const writer = connect(sockPath);
  const [[reader]] = await Promise.all([connected, once(writer, 'connect')]);
  server.close();
  t.after(async () => { reader.destroy(); writer.destroy(); await rm(dir, { recursive: true, force: true }); });

  writer.write(Buffer.alloc(1024 * 1024, 'X'));
  assert.ok(writer.writableLength > 0);
  const done = runBridge(['sb-s3', 'wake'], { SPRITES_URL: `http://127.0.0.1:${apiPort}` }, { stdout: writer });
  writer.destroy();

  await relayClosed;
  const chunks = [];
  await new Promise(resolve => setImmediate(resolve));
  for await (const chunk of reader) chunks.push(chunk);
  const result = await done;
  assert.equal(result.code, 0, result.stderr);
  const output = Buffer.concat(chunks).toString().replace(/^X+/, '');
  assert.equal(output, 'woke\nregistry.example.test/agent:test\n');
});

test('malformed platform JSON logs its whole SyntaxError on both GET and POST create', async t => {
  const secretBody = 'leaked-secret-body-{not-json';
  const createPort = await start(t, createServer((request, response) => {
    if (request.method === 'POST' && request.url === '/v1/sprites') return void response.writeHead(500).end(secretBody);
    if (request.url.endsWith('/v1/sprites/sb-j1')) return void response.writeHead(404).end(secretBody);
    response.writeHead(500).end(secretBody);
  }));
  const postResult = await runBridge(['sb-j1', 'wake'], { SPRITES_URL: `http://127.0.0.1:${createPort}` });
  assert.equal(postResult.code, 1);
  assert.match(postResult.stderr, /sprites-bridge: invalid JSON from GET \/ \(HTTP 404\): SyntaxError: .*"leaked/);
  assert.match(postResult.stderr, /sprites-bridge: invalid JSON from POST \/v1\/sprites \(HTTP 500\): SyntaxError: .*"leaked/);
});

test('keep-alive logs the first failure of a streak, its recovery, and a new streak across socket modes', async t => {
  for (const mode of ['browser', 'screen', 'serve']) {
    let keepAlivePings = 0;
    let connected = false;
    let relaySocket;
    const relayPort = await start(t, createTcpServer(socket => {
      relaySocket = socket;
      connected = true;
      socket.on('error', () => {});
      socket.once('data', () => {
        if (mode === 'browser') socket.write('AGENT-BROWSER\n');
      });
    }));
    const apiPort = await start(t, createServer((request, response) => {
      if (request.url.endsWith('/health')) return void response.end(JSON.stringify({ entrypoint: 'running' }));
      if (connected) {
        keepAlivePings += 1;
        // Pings 1-3 fail (streak 1), pings 4-5 succeed (recovery), pings 6-7 fail (streak 2).
        if ((keepAlivePings >= 1 && keepAlivePings <= 3) || keepAlivePings >= 6) {
          if (keepAlivePings >= 7) relaySocket?.end();
          return void request.socket.destroy();
        }
      }
      response.setHeader('Content-Type', 'application/json');
      response.end(JSON.stringify({ name: 'sb-ka', state: 'running', ip: '127.0.0.1', port: relayPort, image: 'registry.example.test/agent:test' }));
    }));
    const extra = mode === 'serve' ? ['--token', 'a'.repeat(64)] : [];
    const child = spawn(process.execPath, ['--import', localOnly, bridge, 'sb-ka', mode, ...extra,
      '--boot-ms', '10000', '--keepalive-ms', '20', ...(mode === 'browser' ? ['--screen-wait-ms', '200'] : [])], {
      env: { SPRITES_URL: `http://127.0.0.1:${apiPort}`, SPRITES_TOKEN: 'synthetic-token', SPRITES_IMAGE: 'registry.example.test/agent:test' },
      stdio: ['pipe', 'pipe', 'pipe'], timeout: 10000
    });
    let err = '';
    child.stderr.setEncoding('utf8').on('data', chunk => { err += chunk; });
    const [code] = await once(child, 'close');
    assert.equal(code, 0, `${mode} exited ${code}:\n${err}`);
    const failures = err.match(/^sprites-bridge: keep-alive failed \(TypeError\)$/gm) ?? [];
    const recoveries = err.match(/^sprites-bridge: keep-alive recovered$/gm) ?? [];
    assert.equal(failures.length, 2, `${mode} expected 2 streak failures:\n${err}`);
    assert.equal(recoveries.length, 1, `${mode} expected 1 recovery:\n${err}`);
  }
});
