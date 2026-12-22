import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { connect, createServer as createRelay } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { BOUND_MS, waitFor } from './wait-for.mjs';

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
    let entry = '', acked = false, responded = false;
    socket.setEncoding('utf8');
    socket.on('error', () => {});
    socket.on('data', chunk => {
      if (responded) return;
      entry += chunk;
      // Like every relay, it starts the computer's daemon for AGENT-RELAY with the right key.
      if (entry.startsWith('AGENT-RELAY ') && entry.includes('\n')) { responded = true; return void socket.end('{}\n'); }
      // Like the real relay, AGENT-BROWSER answers its ack before reading the script entry.
      if (!acked && entry.startsWith('AGENT-BROWSER ') && entry.includes('\n')) {
        acked = true;
        socket.write('AGENT-BROWSER\n');
      }
      const [hello, line] = entry.split('\n');
      if ((entry.match(/\n/g)?.length ?? 0) < 2) return;
      responded = true;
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
    apiPort: api, relayPort: port, entries, requests,
    run(mode, line, { flags = [], stdout = 'pipe', timeout = 6000 } = {}) {
      const child = spawn(process.execPath, ['--import', localOnly, bridge, name, mode, ...flags, '--boot-ms', '20000'], {
        env: { SPRITES_URL: `http://127.0.0.1:${api}`, SPRITES_TOKEN: 'fictional', SPRITES_IMAGE: 'fictional' },
        stdio: ['pipe', stdout, 'inherit'], timeout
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

test('a clean desktop reply drains to a slow reader with stdin still open', async t => {
  const reply = JSON.stringify({ ok: true, image_b64: 'A'.repeat(60000) });
  const { promise: flushed, resolve } = Promise.withResolvers();
  const fake = await sprite(t, socket => { socket.end(reply, () => resolve()); });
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
  assert.equal(await waitFor(Promise.race([flushed, closed]), BOUND_MS, 'relay did not flush desktop reply'), undefined);
  assert.equal(reader.bytesRead, 0, 'nothing drains stdout before the reader starts');
  const chunks = [];
  t.after(() => {
    if (!t.passed) {
      t.diagnostic(`sprite-bridge-output context: apiPort=${fake.apiPort} relayPort=${fake.relayPort} requests=${JSON.stringify(fake.requests)} bytesRead=${reader.bytesRead} ended=${reader.readableEnded} chunks=${chunks.length}`);
    }
  });
  // Read a few small paused chunks across turns, then drain the rest without
  // timer sleeps that stretched past spawn's 6 s timeout under CI load (#1062).
  for (let i = 0; i < 4 && !reader.readableEnded; i++) {
    const chunk = reader.read(4096);
    if (chunk) chunks.push(chunk);
    await new Promise(next => setImmediate(next));
  }
  for await (const chunk of reader) chunks.push(chunk);

  assert.deepEqual(await waitFor(closed, BOUND_MS, 'bridge did not exit after reader drained'), [0, null]);
  assert.deepEqual(fake.entries, [['AGENT-DESK', action]]);
  assert.deepEqual(fake.requests, [`GET /v1/sprites/${name}`, `GET /v1/sprites/${name}/health`]);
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

test('a clean browser reply drains to a blocked stdout with stdin still open', async t => {
  const reply = `${JSON.stringify({ title: 'Example', text: 'Hello', screenshot: 'A'.repeat(60000) })}\n` +
    `${JSON.stringify({ jsonrpc: '2.0', method: 'agent/exit', params: { code: 0, stderr: '' } })}\n`;
  const { promise: relayClosed, resolve } = Promise.withResolvers();
  const fake = await sprite(t, socket => { socket.once('close', resolve); socket.end(reply); });
  const { reader, writer } = await outputPair(t);
  writer.write(Buffer.alloc(1024 * 1024, 'X'));
  assert.ok(writer.writableLength > 0);
  const entry = '{"command":"node","args":["visit.mjs"]}';
  const { closed } = fake.run('browser', entry, { flags: ['--existing'], stdout: writer });
  writer.destroy();

  await relayClosed;
  const chunks = [];
  for await (const chunk of reader) chunks.push(chunk);

  assert.deepEqual(await closed, [0, null]);
  assert.deepEqual(fake.entries, [['AGENT-BROWSER', entry]]);
  const padded = Buffer.concat(chunks).toString();
  assert.ok(padded.startsWith('X'), 'the output buffer was prefilled');
  const output = padded.replace(/^X+/, '');
  assert.equal(output.length, reply.length, 'exit 0 must not truncate the browser reply or agent/exit line');
  assert.ok(output === reply, 'the bridge must forward the browser reply byte for byte');
});

test('clean screen and command replies drain to a blocked stdout with stdin still open', async t => {
  const reply = `head:${'B'.repeat(60000)}:tail\n`;
  for (const mode of ['screen', 'command']) {
    const { promise: relayClosed, resolve } = Promise.withResolvers();
    const fake = await sprite(t, socket => { socket.once('close', resolve); socket.end(reply); });
    const { reader, writer } = await outputPair(t);
    writer.write(Buffer.alloc(1024 * 1024, 'X'));
    assert.ok(writer.writableLength > 0);
    const { closed } = fake.run(mode, 'fictional entry', { stdout: writer });
    writer.destroy();

    await relayClosed;
    const chunks = [];
    for await (const chunk of reader) chunks.push(chunk);

    assert.deepEqual(await closed, [0, null]);
    const output = Buffer.concat(chunks).toString().replace(/^X+/, '');
    assert.equal(output.length, reply.length, `${mode} exit 0 must not truncate buffered stdout`);
    assert.ok(output === reply, `${mode} must forward its reply byte for byte`);
  }
});

test('a browser relay reset after ack is an error, not a clean exit', async t => {
  const { promise: connected, resolve } = Promise.withResolvers();
  const fake = await sprite(t, socket => { socket.write('{"title":'); resolve(socket); });
  const entry = '{"command":"node","args":["visit.mjs"]}';
  const { child, closed } = fake.run('browser', entry, { flags: ['--existing'] });
  assert.deepEqual(await once(child.stdout, 'data'), [Buffer.from('{"title":')]);
  (await connected).resetAndDestroy();
  assert.deepEqual(await closed, [1, null]);
  assert.deepEqual(fake.entries, [['AGENT-BROWSER', entry]]);
});

test('a peer that closes or resets while stdin is still piping drains blocked stdout and exits 1', async t => {
  const reply = 'A'.repeat(65536);
  for (const [mode, flags] of [['desk', ['--existing']], ['desk', []], ['command', []], ['screen', []]]) {
    const { promise: gotSocket, resolve: onSocket } = Promise.withResolvers();
    let seen = '';
    const fake = await sprite(t, socket => {
      socket.on('data', chunk => { seen += chunk; });
      socket.write('{');
      onSocket(socket);
    });
    const waitSeen = (socket, marker) => new Promise(resolve => {
      const check = () => { if (seen.includes(marker)) { socket.off('data', check); resolve(); } };
      socket.on('data', check);
      check();
    });

    const { reader, writer } = await outputPair(t);
    const { child, closed } = fake.run(mode, '{"action":"screenshot"}', { flags, stdout: writer });

    // Causal sync 1: child forwarded the first byte before we block stdout.
    const socket = await gotSocket;
    await once(reader, 'readable');
    assert.deepEqual(reader.read(1), Buffer.from('{'));

    // Fill stdout's kernel buffer so reply queues in child's process.stdout.
    writer.write(Buffer.alloc(1024 * 1024, 'X'));
    assert.ok(writer.writableLength > 0);
    writer.destroy();

    // Causal sync 2: two stdin->socket round-trips guarantee child's event loop
    // has read reply from socket into blocked process.stdout before reset.
    await new Promise(resolve => socket.write(reply, resolve));
    child.stdin.write('SYNC1\n');
    await waitSeen(socket, 'SYNC1\n');
    child.stdin.write('SYNC2\n');
    await waitSeen(socket, 'SYNC2\n');

    // Keep stdin piping while the peer resets.
    child.stdin.write(Buffer.alloc(1024 * 1024, 'z'));
    socket.resetAndDestroy();

    const chunks = [];
    for await (const chunk of reader) chunks.push(chunk);

    assert.deepEqual(await closed, [1, null], `${mode} ${flags.join(' ')} must exit 1 on relay reset`);
    const output = Buffer.concat(chunks).toString().replace(/^X+/, '');
    assert.equal(output.length, reply.length, `${mode} ${flags.join(' ')} must drain buffered stdout before exiting 1`);
    assert.ok(output === reply, `${mode} ${flags.join(' ')} must forward buffered stdout byte for byte`);
  }
});

test('browser mode exits immediately without waiting for stdin when the relay closes without a browser spawner', async t => {
  const devtools = createServer((_request, response) => response.writeHead(404).end());
  await start(t, devtools);
  const api = await spritesStandIn(await privateDir('bridge-stdin-unref-'), { guestFiles: true });
  t.after(() => api.close());
  const env = { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image };
  const tuning = ['--cdp-port', String(devtools.address().port), '--screen-wait-ms', '15000'];
  const wake = spawn(process.execPath, ['--import', localOnly, bridge, 'ss-unref-c1', 'wake', ...tuning], { env, stdio: ['ignore', 'ignore', 'inherit'], timeout: 6000 });
  assert.deepEqual(await once(wake, 'close'), [0, null]);

  const child = spawn(process.execPath, ['--import', localOnly, bridge, 'ss-unref-c1', 'browser', '--woken', ...tuning], {
    env, stdio: ['pipe', 'pipe', 'inherit']
  });
  t.after(() => child.kill('SIGKILL'));
  child.stdin.on('error', () => {});
  child.stdin.write(`${JSON.stringify({ command: 'node', args: ['/opt/agent/visit.mjs', 'https://example.test/'], env: {} })}\n`);
  const [code, signal] = await waitFor(once(child, 'close'), BOUND_MS, 'bridge hung with child.stdin open');
  assert.equal(signal, null);
  assert.equal(typeof code, 'number');
});
