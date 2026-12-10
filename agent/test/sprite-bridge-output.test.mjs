import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { connect, createServer as createRelay } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const bridge = fileURLToPath(new URL('../sprites-bridge.mjs', import.meta.url));
const localOnly = fileURLToPath(new URL('./local-only.mjs', import.meta.url));
const name = 'test-bridge-output';

async function start(t, server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); }));
  return server.address().port;
}

async function sprite(t, respond) {
  const requests = [], entries = [];
  const port = await start(t, createRelay(socket => {
    let entry = '';
    socket.setEncoding('utf8');
    socket.on('error', () => {});
    socket.on('data', chunk => {
      entry += chunk;
      // Like every relay, it starts the computer's daemon for AGENT-RELAY with the right key.
      if (entry.startsWith('AGENT-RELAY ') && entry.includes('\n')) return void socket.end('{}\n');
      const [hello, line] = entry.split('\n');
      if ((entry.match(/\n/g)?.length ?? 0) !== 2) return;
      entries.push([hello.split(' ')[0], line]);
      respond(socket);
    });
  }));
  const api = await start(t, createServer((request, response) => {
    requests.push(`${request.method} ${request.url}`);
    response.setHeader('Content-Type', 'application/json');
    response.end(JSON.stringify(request.url.endsWith('/health') ? { entrypoint: 'running' } :
      { name, state: 'running', ip: '127.0.0.1', port }));
  }));
  return {
    entries, requests,
    run(mode, line, { flags = [], stdout = 'pipe' } = {}) {
      const child = spawn(process.execPath, ['--import', localOnly, bridge, name, mode, ...flags], {
        env: { SPRITES_URL: `http://127.0.0.1:${api}`, SPRITES_TOKEN: 'fictional', SPRITES_IMAGE: 'fictional', SPRITES_BOOT_MS: '20000' },
        stdio: ['pipe', stdout, 'inherit'], timeout: 6000
      });
      child.stdin.on('error', () => {});
      child.stdin.write(`${line}\n`);
      return { child, closed: once(child, 'close') };
    }
  };
}

async function outputPair(t) {
  // Own both ends so child_process cannot resume the slow reader when the
  // child exits and discard data before the test has read it.
  const dir = await mkdtemp(join(tmpdir(), 'desk-out-'));
  const path = join(dir, 'stdout');
  const server = createRelay({ pauseOnConnect: true }).listen(path);
  await once(server, 'listening');
  const connected = once(server, 'connection');
  const writer = connect(path);
  const [[reader]] = await Promise.all([connected, once(writer, 'connect')]);
  server.close();
  t.after(async () => { reader.destroy(); writer.destroy(); await rm(dir, { recursive: true, force: true }); });
  return { reader, writer };
}

test('a clean desktop reply drains to a slow reader with stdin still open', { skip: 'Quarantined: under load the bridge child ends in SIGTERM before the slow reader drains it (owner: core, #1062, docs/flaky-tests.md)' }, async t => {
  const reply = JSON.stringify({ ok: true, image_b64: 'A'.repeat(60000) });
  const { promise: replying, resolve } = Promise.withResolvers();
  const fake = await sprite(t, socket => { socket.end(reply); resolve(); });
  const { reader, writer } = await outputPair(t);
  // Fill the kernel buffer first, so this short reply queues even if the
  // relay has already closed. Destroy our writer after handing its fd over
  // to the bridge: only the already written padding stays in the buffer.
  writer.write(Buffer.alloc(1024 * 1024, 'X'));
  assert.ok(writer.writableLength > 0);
  const action = '{"action":"screenshot"}';
  const { closed } = fake.run('desk', action, { flags: ['--existing'], stdout: writer });
  writer.destroy();

  // Keep stdin open as deskAction does; the child must still close on its own.
  assert.equal(await Promise.race([replying, closed]), undefined);
  await delay(200);
  assert.equal(reader.bytesRead, 0, 'nothing drains stdout before the reader starts');
  const chunks = [];
  while (!reader.readableEnded) {
    const chunk = reader.read(4096);
    if (chunk) chunks.push(chunk);
    await delay(2);
  }

  assert.deepEqual(await closed, [0, null]);
  assert.deepEqual(fake.entries, [['AGENT-DESK', action]]);
  assert.deepEqual(fake.requests, [`GET /v1/sprites/${name}`, `GET /v1/sprites/${name}/health`, `GET /v1/sprites/${name}`]);
  const padded = Buffer.concat(chunks).toString();
  assert.ok(padded.startsWith('X'), 'the output buffer was prefilled');
  const output = padded.replace(/^X+/, '');
  assert.equal(output.length, reply.length, 'exit 0 must not truncate the reply');
  assert.ok(output === reply, 'the bridge must forward the reply byte for byte');
});

test('relay close keeps the ordinary and retained empty desktop statuses', async t => {
  const fake = await sprite(t, socket => socket.end());
  const action = '{"action":"screenshot"}';
  for (const [flags, code] of [[[], 0], [['--existing'], 3]]) {
    const { child, closed } = fake.run('desk', action, { flags });
    child.stdout.resume();
    assert.deepEqual(await closed, [code, null]);
  }
  assert.deepEqual(fake.entries, Array(2).fill(['AGENT-DESK', action]));
});

test('a retained desktop relay reset after replying is an error, not an old relay', async t => {
  const { promise: connected, resolve } = Promise.withResolvers();
  const fake = await sprite(t, socket => { socket.write('{'); resolve(socket); });
  const action = '{"action":"screenshot"}';
  const { child, closed } = fake.run('desk', action, { flags: ['--existing'] });
  assert.deepEqual(await once(child.stdout, 'data'), [Buffer.from('{')]);
  (await connected).resetAndDestroy();
  assert.deepEqual(await closed, [1, null]);
  assert.deepEqual(fake.entries, [['AGENT-DESK', action]]);
});

test('screen and command still copy their data and exit on clean relay close', async t => {
  const fake = await sprite(t, socket => socket.end('relay output'));
  for (const mode of ['screen', 'command']) {
    const { child, closed } = fake.run(mode, 'fictional entry');
    let output = '';
    for await (const chunk of child.stdout) output += chunk;
    assert.deepEqual(await closed, [0, null]);
    assert.equal(output, 'relay output');
  }
  assert.deepEqual(fake.entries, [['AGENT-SCREEN', 'fictional entry'], ['AGENT-COMMAND', 'fictional entry']]);
});
