// A relay older than AGENT-COMMAND reads only its hello and hangs up on the
// rest, which Linux often answers with a reset. On a Sprite the bridge has
// just woken, the screen check takes that reset as an old relay (the screen
// is up), not as a failed check, and the desktop action still runs. Through
// the bridge's real entry (node sprites-bridge.mjs <sprite> desk) against a
// local platform and relay. Names, tokens and images are made up.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { createServer as createTcpServer } from 'node:net';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const bridge = fileURLToPath(new URL('../sprites-bridge.mjs', import.meta.url));
const localOnly = fileURLToPath(new URL('./local-only.mjs', import.meta.url));
const IMAGE = 'registry.example.test/agent:test';

async function listen(t, server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise(resolve => { server.closeAllConnections?.(); server.close(resolve); }));
  return server.address().port;
}

test('a just-woken Sprite whose relay resets the screen check after its hello still runs the desktop action', async t => {
  const hellos = [];
  const relay = await listen(t, createTcpServer(socket => {
    socket.on('error', () => {});
    socket.once('data', chunk => {
      const hello = chunk.toString('latin1').split(' ')[0];
      hellos.push(hello);
      if (hello === 'AGENT-COMMAND') return void socket.resetAndDestroy();
      if (hello === 'AGENT-RELAY') return void socket.end('PI-ENV 1\n');
      socket.end('{"ok":true,"result":"captured"}\n');
    });
  }));
  let state = 'stopped';
  const api = await listen(t, createServer((request, response) => {
    response.setHeader('Content-Type', 'application/json');
    if (request.method === 'POST' && request.url.endsWith('/start')) { state = 'running'; return void response.end(JSON.stringify({ state })); }
    if (request.url.endsWith('/health')) return void response.end(JSON.stringify({ entrypoint: state }));
    response.end(JSON.stringify({ name: 'fictional-sprite', state, ip: '127.0.0.1', port: relay, image: IMAGE }));
  }));

  const child = spawn(process.execPath, ['--import', localOnly, bridge, 'fictional-sprite', 'desk', '--boot-ms', '3000'], {
    env: { SPRITES_TOKEN: 'synthetic-token', SPRITES_IMAGE: IMAGE, SPRITES_URL: `http://127.0.0.1:${api}` },
    stdio: ['pipe', 'pipe', 'pipe'], timeout: 15000
  });
  let stdout = '', stderr = '';
  child.stdout.setEncoding('utf8').on('data', chunk => { stdout += chunk; });
  child.stderr.setEncoding('utf8').on('data', chunk => { stderr += chunk; });
  child.stdin.end('{"action":"screenshot"}\n');
  const [code] = await once(child, 'close');

  assert.equal(code, 0, stderr);
  assert.ok(hellos.includes('AGENT-COMMAND'), `the screen was checked: ${hellos.join(', ')}`);
  assert.equal(hellos.at(-1), 'AGENT-DESK');
  assert.equal(stdout, '{"ok":true,"result":"captured"}\n');
});
