import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { createServer as createTcpServer } from 'node:net';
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

function runBridge(args, env) {
  const child = spawn(process.execPath, ['--import', localOnly, bridge, ...args, '--boot-ms', '10000'], {
    env: {
      SPRITES_TOKEN: 'synthetic-token',
      SPRITES_IMAGE: 'registry.example.test/agent:test',
      ...env
    },
    stdio: ['pipe', 'pipe', 'pipe'],
    timeout: 10000
  });
  let out = '', err = '';
  child.stdin.on('error', () => {});
  child.stdout.setEncoding('utf8').on('data', chunk => { out += chunk; });
  child.stderr.setEncoding('utf8').on('data', chunk => { err += chunk; });
  return {
    child,
    stdout: () => out,
    stderr: () => err,
    closed: once(child, 'close').then(([code, signal]) => ({ code, signal, stdout: out, stderr: err }))
  };
}

test('2xx unparseable JSON from the platform API fails loud with its status and whole error', async t => {
  const apiPort = await start(t, createServer((request, response) => {
    response.writeHead(200, { 'Content-Type': 'text/plain' });
    response.end('not-json-BODY-SENTINEL-200');
  }));

  const { child, closed } = runBridge(['sb-loud-200', 'state'], { SPRITES_URL: `http://127.0.0.1:${apiPort}` });
  child.stdin.end();
  const result = await closed;

  assert.equal(result.code, 1);
  assert.equal(result.signal, null);
  assert.doesNotMatch(result.stderr, NODE_FOOTER);
  assert.match(result.stderr, /^sprites-bridge: invalid JSON from GET \/ \(HTTP 200\): SyntaxError: .*"not-json.*$/m);
});

test('non-2xx unparseable JSON keeps {} and writes the status to stderr without leaking the body', async t => {
  let nextStatus = 404;
  let nextBody = '<html>Not Found BODY-SENTINEL-404</html>';
  const apiPort = await start(t, createServer((request, response) => {
    response.writeHead(nextStatus, { 'Content-Type': 'text/html' });
    response.end(nextBody);
  }));
  const env = { SPRITES_URL: `http://127.0.0.1:${apiPort}` };

  const missing = runBridge(['sb-loud-404', 'state'], env);
  missing.child.stdin.end();
  const missingResult = await missing.closed;
  assert.equal(missingResult.code, 0, missingResult.stderr);
  assert.equal(missingResult.stdout, 'missing\n');
  assert.match(missingResult.stderr, /^sprites-bridge: invalid JSON from GET \/ \(HTTP 404\): SyntaxError: .+$/m);

  nextStatus = 502;
  nextBody = '<html>Bad Gateway BODY-SENTINEL-502</html>';
  const gateway = runBridge(['sb-loud-502', 'state'], env);
  gateway.child.stdin.end();
  const gatewayResult = await gateway.closed;
  assert.equal(gatewayResult.code, 1);
  assert.match(gatewayResult.stderr, /^sprites-bridge: invalid JSON from GET \/ \(HTTP 502\): SyntaxError: .+$/m);
  assert.match(gatewayResult.stderr, /^sprites-bridge: looking up the sprite failed \(502\)/m);
});

test('keepAlive writes status or error name once per failure run across recovery and keeps the bridge up', async t => {
  const modes = [
    { label: 'browser', name: 'sb-ka-browser', args: ['sb-ka-browser', 'browser'], hello: 'AGENT-BROWSER', ack: 'AGENT-BROWSER\n' },
    { label: 'command', name: 'sb-ka-command', args: ['sb-ka-command', 'command'], hello: 'AGENT-COMMAND', ack: null },
    { label: 'serve', name: 'sb-ka-serve', args: ['sb-ka-serve', 'serve', '--token', '0'.repeat(16)], hello: 'AGENT-RELAY', ack: null }
  ];

  for (const mode of modes) {
    let relayReady = false;
    let pingStep = 0;
    const { promise: allPingsDone, resolve: resolvePingsDone } = Promise.withResolvers();

    const relayPort = await start(t, createTcpServer(socket => {
      let seen = '';
      let helloDone = false;
      socket.setEncoding('utf8');
      socket.on('error', () => {});
      socket.on('data', chunk => {
        seen += chunk;
        if (!helloDone) {
          const nl = seen.indexOf('\n');
          if (nl < 0) return;
          assert.ok(seen.startsWith(`${mode.hello} `), `${mode.label}: unexpected hello ${seen.slice(0, nl)}`);
          helloDone = true;
          seen = seen.slice(nl + 1);
          relayReady = true;
          if (mode.ack) socket.write(mode.ack);
        }
        if (seen.includes('ping\n')) {
          socket.write('pong\n');
          socket.end();
        }
      });
    }));

    const apiPort = await start(t, createServer((request, response) => {
      const okPayload = () => {
        response.writeHead(200, { 'Content-Type': 'application/json' });
        if (request.url.endsWith('/health')) return void response.end(JSON.stringify({ entrypoint: 'running' }));
        response.end(JSON.stringify({ name: mode.name, state: 'running', ip: '127.0.0.1', port: relayPort }));
      };
      if (!relayReady) return okPayload();

      pingStep += 1;
      if (pingStep <= 2) {
        response.writeHead(500, { 'Content-Type': 'application/json' });
        return void response.end(JSON.stringify({ error: 'down' }));
      }
      if (pingStep === 3) {
        response.writeHead(503, { 'Content-Type': 'application/json' });
        return void response.end(JSON.stringify({ error: 'down' }));
      }
      if (pingStep === 4) return okPayload();
      if (pingStep >= 5) {
        if (pingStep === 7) resolvePingsDone();
        return void request.socket.destroy();
      }
      return okPayload();
    }));

    const { child, closed } = runBridge([...mode.args, '--keepalive-ms', '25'], {
      SPRITES_URL: `http://127.0.0.1:${apiPort}`
    });

    await allPingsDone;
    child.stdin.write('ping\n');
    const result = await closed;

    assert.equal(result.code, 0, `${mode.label} exited ${result.code}:\n${result.stderr}`);
    assert.equal(result.signal, null);
    assert.doesNotMatch(result.stderr, NODE_FOOTER);
    assert.match(result.stdout, /pong\n/, `${mode.label}: bridge stopped relaying after keep-alive failures`);

    const lines = result.stderr.split('\n').filter(line => line.includes('keep-alive'));
    assert.equal(lines.length, 3, `${mode.label}: expected 3 keep-alive lines, got ${lines.length}:\n${result.stderr}`);
    assert.match(lines[0], /^sprites-bridge: keep-alive failed \(500\)$/, `${mode.label}: line 0`);
    assert.match(lines[1], /^sprites-bridge: keep-alive recovered$/, `${mode.label}: line 1`);
    assert.match(lines[2], /^sprites-bridge: keep-alive failed \(TypeError\)$/, `${mode.label}: line 2`);
  }
});
