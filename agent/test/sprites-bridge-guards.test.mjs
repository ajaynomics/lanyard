// The bridge's guards on what the platform answers, each through its real
// entry (node sprites-bridge.mjs <sprite> <mode>) against a local platform:
// a refused start, stop, delete or lookup is said on one line and stops
// there, never carried on as if it worked. Names, tokens and images are made up.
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

// A platform answering `route(method, path)` with [status, json], noting each call.
async function platform(t, route) {
  const calls = [];
  const port = await listen(t, createServer((request, response) => {
    const path = request.url.replace(/^\/v1\/sprites\/[^/?]+/, '');
    calls.push(`${request.method} ${path || '/'}`);
    const [status, json] = route(request.method, path || '/');
    response.writeHead(status, { 'Content-Type': 'application/json' });
    response.end(JSON.stringify(json));
  }));
  return { calls, url: `http://127.0.0.1:${port}` };
}

function run(args, env) {
  const child = spawn(process.execPath, ['--import', localOnly, bridge, ...args, '--boot-ms', '3000'], {
    env: { SPRITES_TOKEN: 'synthetic-token', SPRITES_IMAGE: IMAGE, ...env },
    stdio: ['ignore', 'pipe', 'pipe'], timeout: 15000
  });
  let stdout = '', stderr = '';
  child.stdout.setEncoding('utf8').on('data', chunk => { stdout += chunk; });
  child.stderr.setEncoding('utf8').on('data', chunk => { stderr += chunk; });
  return once(child, 'close').then(([code]) => ({ code, stdout, stderr }));
}

// A Sprite that is `state`, whose relay is at `relay` once running, with the
// given answers for anything else.
const sprite = (relay, { state = 'running', ...answers } = {}) => {
  let now = state;
  return (method, path) => {
    const key = `${method} ${path}`;
    if (answers[key]) return answers[key]();
    if (key === 'POST /start') { now = 'running'; return [200, { state: now }]; }
    if (key === 'POST /stop') { now = 'stopped'; return [200, {}]; }
    if (path === '/health') return [200, { entrypoint: now === 'running' ? 'running' : 'stopped' }];
    if (key === 'GET /') return [200, { name: 'fictional-sprite', state: now, ip: '127.0.0.1', port: relay, image: IMAGE }];
    return [404, { code: 'not_found' }];
  };
};

// A relay that hangs up on any key without a byte, as one does on a wrong key.
const refusingRelay = t => listen(t, createTcpServer(socket => {
  socket.on('error', () => {});
  socket.once('data', () => socket.end());
}));

// A relay that takes the key, answering as the daemon it starts does.
const acceptingRelay = t => listen(t, createTcpServer(socket => {
  socket.on('error', () => {});
  socket.once('data', () => socket.end('PI-ENV 1\n'));
}));

test('each timing takes a whole number of milliseconds, and nothing else, before asking the platform anything', async t => {
  const { calls, url } = await platform(t, sprite(1));
  for (const flag of ['--keepalive-ms', '--screen-wait-ms']) {
    for (const ms of ['', '0', '-5', '1.5', 'soon']) {
      const result = await run(['fictional-sprite', 'serve', '--token', 'a'.repeat(32), flag, ms], { SPRITES_URL: url });
      assert.equal(result.code, 1, `${flag} ${ms}`);
      assert.equal(result.stderr, `sprites-bridge: ${flag} needs a whole number of milliseconds\n`, `${flag} ${ms}`);
    }
  }
  // run() gives --boot-ms already: a second is refused too.
  const twice = await run(['fictional-sprite', 'state', '--boot-ms', '3000'], { SPRITES_URL: url });
  assert.deepEqual([twice.code, twice.stderr], [1, 'sprites-bridge: --boot-ms is given twice\n']);
  for (const port of ['', '0', '65536', 'x']) {
    const result = await run(['fictional-sprite', 'state', '--cdp-port', port], { SPRITES_URL: url });
    assert.deepEqual([result.code, result.stderr], [1, 'sprites-bridge: --cdp-port needs a port\n'], port);
  }
  assert.deepEqual(calls, []);
});

test('without SPRITES_TOKEN or SPRITES_URL it says which, and asks the platform nothing', async t => {
  const { calls, url } = await platform(t, sprite(1));
  const noToken = await run(['fictional-sprite', 'state'], { SPRITES_TOKEN: '', SPRITES_URL: url });
  assert.equal(noToken.code, 1);
  assert.equal(noToken.stderr, 'sprites-bridge: SPRITES_TOKEN is not set\n');
  const noUrl = await run(['fictional-sprite', 'state'], { SPRITES_URL: '' });
  assert.equal(noUrl.code, 1);
  assert.equal(noUrl.stderr, 'sprites-bridge: SPRITES_URL is not set\n');
  assert.deepEqual(calls, []);
});

test('--awake without serve --token is refused with usage and asks the platform nothing', async t => {
  const { calls, url } = await platform(t, sprite(1));
  for (const args of [['fictional-sprite', 'state', '--awake'], ['fictional-sprite', 'wake', '--awake'], ['fictional-sprite', 'serve', '--awake']]) {
    const result = await run(args, { SPRITES_URL: url });
    assert.equal(result.code, 1, args.join(' '));
    assert.match(result.stderr, /^sprites-bridge: usage:/, `${args.join(' ')}: ${result.stderr}`);
  }
  assert.deepEqual(calls, []);
});

test('serve --token --awake with SPRITES_RELAY=connect skips GET sprite and GET health', async t => {
  const calls = [];
  const route = sprite(1);
  const server = createServer((request, response) => {
    const path = request.url.replace(/^\/v1\/sprites\/[^/?]+/, '');
    calls.push(`${request.method} ${path || '/'}`);
    const [status, json] = route(request.method, path || '/');
    response.writeHead(status, { 'Content-Type': 'application/json' });
    response.end(JSON.stringify(json));
  });
  server.on('upgrade', (request, socket) => {
    calls.push(`UPGRADE ${request.url}`);
    socket.on('error', () => {});
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n');
    socket.once('data', () => socket.end('PI-ENV 1\n'));
  });
  const port = await listen(t, server);
  const result = await run(['fictional-sprite', 'serve', '--token', 'a'.repeat(32), '--awake'], {
    SPRITES_URL: `http://127.0.0.1:${port}`, SPRITES_RELAY: 'connect'
  });
  assert.equal(result.code, 0, result.stderr);
  assert.equal(result.stdout, 'PI-ENV 1\n');
  assert.deepEqual(calls, ['UPGRADE /v2/sprites/fictional-sprite/connect']);
});

test('serve --token --awake falls back to running() when the Sprite is stopped or missing', async t => {
  const relay = await acceptingRelay(t);
  const stopped = await platform(t, sprite(relay, { state: 'stopped' }));
  const started = await run(['fictional-sprite', 'serve', '--token', 'a'.repeat(32), '--awake'], {
    SPRITES_URL: stopped.url
  });
  assert.equal(started.code, 0, started.stderr);
  assert.equal(started.stdout, 'PI-ENV 1\n');
  assert.ok(stopped.calls.includes('POST /start'), stopped.calls.join(', '));
  assert.ok(stopped.calls.includes('GET /health'), stopped.calls.join(', '));

  let created = false;
  const missing = await platform(t, (method, path) => {
    if (method === 'POST' && path === '/v1/sprites') {
      created = true;
      return [201, { name: 'fictional-sprite', state: 'running', ip: '127.0.0.1', port: relay, image: IMAGE }];
    }
    if (!created && method === 'GET' && path === '/') return [404, { code: 'not_found' }];
    if (method === 'GET' && path === '/health') return [200, { entrypoint: 'running' }];
    if (method === 'GET' && path === '/') return [200, { name: 'fictional-sprite', state: 'running', ip: '127.0.0.1', port: relay, image: IMAGE }];
    return [404, { code: 'not_found' }];
  });
  const made = await run(['fictional-sprite', 'serve', '--token', 'a'.repeat(32), '--awake'], {
    SPRITES_URL: missing.url
  });
  assert.equal(made.code, 0, made.stderr);
  assert.equal(made.stdout, 'PI-ENV 1\n');
  assert.ok(missing.calls.includes('POST /v1/sprites'), missing.calls.join(', '));
  assert.ok(missing.calls.includes('GET /health'), missing.calls.join(', '));
});

test('serve --token without --awake still runs running() to check health and wake stopped Sprites', async t => {
  // Without SPRITES_RELAY=connect on an already-running Sprite, serve without --awake must still run running() (GET /health).
  const relay = await acceptingRelay(t);
  const direct = await platform(t, sprite(relay, { state: 'running' }));
  const directResult = await run(['fictional-sprite', 'serve', '--token', 'a'.repeat(32)], {
    SPRITES_URL: direct.url
  });
  assert.equal(directResult.code, 0, directResult.stderr);
  assert.equal(directResult.stdout, 'PI-ENV 1\n');
  assert.deepEqual(direct.calls, ['GET /', 'GET /health']);

  // With SPRITES_RELAY=connect on a stopped Sprite, serve without --awake must still run running() to start it and check /health.
  const calls = [];
  const route = sprite(1, { state: 'stopped' });
  const server = createServer((request, response) => {
    const path = request.url.replace(/^\/v1\/sprites\/[^/?]+/, '');
    calls.push(`${request.method} ${path || '/'}`);
    const [status, json] = route(request.method, path || '/');
    response.writeHead(status, { 'Content-Type': 'application/json' });
    response.end(JSON.stringify(json));
  });
  server.on('upgrade', (request, socket) => {
    calls.push(`UPGRADE ${request.url}`);
    socket.on('error', () => {});
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n');
    socket.once('data', () => socket.end('PI-ENV 1\n'));
  });
  const port = await listen(t, server);
  const connectResult = await run(['fictional-sprite', 'serve', '--token', 'a'.repeat(32)], {
    SPRITES_URL: `http://127.0.0.1:${port}`, SPRITES_RELAY: 'connect'
  });
  assert.equal(connectResult.code, 0, connectResult.stderr);
  assert.equal(connectResult.stdout, 'PI-ENV 1\n');
  assert.ok(calls.includes('POST /start'), calls.join(', '));
  assert.ok(calls.includes('GET /health'), calls.join(', '));
  assert.ok(calls.includes('UPGRADE /v2/sprites/fictional-sprite/connect'), calls.join(', '));
});

test('serve --token --awake falls back to running() when a running Sprite reports ip: null', async t => {
  const relay = await acceptingRelay(t);
  let healthy = false;
  const noIp = await platform(t, (method, path) => {
    if (method === 'GET' && path === '/health') { healthy = true; return [200, { entrypoint: 'running' }]; }
    if (method === 'GET' && path === '/') return [200, { name: 'fictional-sprite', state: 'running', ip: healthy ? '127.0.0.1' : null, port: relay, image: IMAGE }];
    return [404, { code: 'not_found' }];
  });
  const result = await run(['fictional-sprite', 'serve', '--token', 'a'.repeat(32), '--awake'], {
    SPRITES_URL: noIp.url
  });
  assert.equal(result.code, 0, result.stderr);
  assert.equal(result.stdout, 'PI-ENV 1\n');
  assert.deepEqual(noIp.calls, ['GET /', 'GET /', 'GET /health', 'GET /']);
});

test('ensureRunning refreshes GET / after wake under SPRITES_RELAY=connect and when a running Sprite lacks ip', async t => {
  // B2_drop_woke: waking a stopped Sprite under SPRITES_RELAY=connect (woke === true, throughPlatform === true) must still refresh GET / after /health.
  const wokeCalls = [];
  let started = false;
  const wokeServer = createServer((request, response) => {
    const path = request.url.replace(/^\/v1\/sprites\/[^/?]+/, '');
    wokeCalls.push(`${request.method} ${path || '/'}`);
    let status = 404, json = { code: 'not_found' };
    if (request.method === 'POST' && path === '/start') { started = true; status = 200; json = { state: 'running' }; }
    else if (request.method === 'GET' && path === '/health') { status = 200; json = { entrypoint: 'running' }; }
    else if (request.method === 'GET' && (path === '' || path === '/')) {
      status = 200;
      json = { name: 'fictional-sprite', state: started ? 'running' : 'stopped', image: started ? `${IMAGE}-fresh` : IMAGE };
    }
    response.writeHead(status, { 'Content-Type': 'application/json' });
    response.end(JSON.stringify(json));
  });
  wokeServer.on('upgrade', (request, socket) => {
    wokeCalls.push(`UPGRADE ${request.url}`);
    socket.on('error', () => {});
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n');
    socket.once('data', () => socket.end('PI-ENV 1\n'));
  });
  const wokePort = await listen(t, wokeServer);
  const wokeResult = await run(['fictional-sprite', 'wake'], {
    SPRITES_URL: `http://127.0.0.1:${wokePort}`, SPRITES_RELAY: 'connect'
  });
  assert.equal(wokeResult.code, 0, wokeResult.stderr);
  assert.equal(wokeResult.stdout, `woke\n${IMAGE}-fresh\n`);
  assert.deepEqual(wokeCalls, ['GET /', 'POST /start', 'GET /health', 'GET /', 'UPGRADE /v2/sprites/fictional-sprite/connect']);

  // B2_drop_no_ip: an already-running Sprite without ip under !throughPlatform (woke === false) must still refresh GET / after /health.
  let healthy = false;
  const missingIp = await platform(t, (method, path) => {
    if (method === 'GET' && path === '/health') { healthy = true; return [200, { entrypoint: 'running' }]; }
    if (method === 'GET' && path === '/') return [200, { name: 'fictional-sprite', state: 'running', ip: healthy ? '127.0.0.1' : null, port: 1, image: IMAGE }];
    return [404, { code: 'not_found' }];
  });
  const directWake = await run(['fictional-sprite', 'wake'], { SPRITES_URL: missingIp.url });
  assert.equal(directWake.code, 0, directWake.stderr);
  assert.equal(directWake.stdout, `${IMAGE}\n`);
  assert.deepEqual(missingIp.calls, ['GET /', 'GET /health', 'GET /']);

  // Complementary guard: an already-running Sprite without ip under SPRITES_RELAY=connect (throughPlatform === true) skips trailing GET /.
  const connectNoIp = await platform(t, (method, path) => {
    if (method === 'GET' && path === '/health') return [200, { entrypoint: 'running' }];
    if (method === 'GET' && path === '/') return [200, { name: 'fictional-sprite', state: 'running', ip: null, image: IMAGE }];
    return [404, { code: 'not_found' }];
  });
  const connectWake = await run(['fictional-sprite', 'wake'], { SPRITES_URL: connectNoIp.url, SPRITES_RELAY: 'connect' });
  assert.equal(connectWake.code, 0, connectWake.stderr);
  assert.equal(connectWake.stdout, `${IMAGE}\n`);
  assert.deepEqual(connectNoIp.calls, ['GET /', 'GET /health']);
});

test('a stopped Sprite the platform refuses to start fails the wake there, without waiting for its relay', async t => {
  const { calls, url } = await platform(t, sprite(1, { state: 'stopped', 'POST /start': () => [500, { code: 'start_failed' }] }));
  const result = await run(['fictional-sprite', 'wake'], { SPRITES_URL: url });
  assert.equal(result.code, 1);
  assert.equal(result.stderr, 'sprites-bridge: starting the sprite failed (500 start_failed)\n');
  assert.ok(!calls.includes('GET /health'), calls.join(', '));
});

test('a running Sprite with no address fails the wake, saying so', async t => {
  const { url } = await platform(t, sprite(1, { 'GET /': () => [200, { name: 'fictional-sprite', state: 'running', image: IMAGE }] }));
  const result = await run(['fictional-sprite', 'wake'], { SPRITES_URL: url });
  assert.equal(result.code, 1);
  assert.equal(result.stderr, 'sprites-bridge: reading the sprite address failed (200)\n');
});

test('guest files written but the stop refused: said, and the Sprite is not started again', async t => {
  const relay = await acceptingRelay(t);
  const { calls, url } = await platform(t, sprite(relay, { state: 'stopped',
    'POST /files:batch': () => [200, {}], 'POST /stop': () => [500, { code: 'stop_failed' }] }));
  const result = await run(['fictional-sprite', 'wake', '--guest-files'], { SPRITES_URL: url });
  assert.equal(result.code, 0, result.stderr);
  assert.match(result.stderr, /^sprites-bridge: guest files written on fictional-sprite, but stopping it to load them failed \(500 stop_failed\); they load at its next start$/m);
  assert.equal(calls.filter(call => call === 'POST /start').length, 1, calls.join(', '));
});

test('a relay key written but the stop refused: said, and the Sprite is not started again', async t => {
  const relay = await refusingRelay(t);
  const { calls, url } = await platform(t, sprite(relay, { state: 'stopped',
    'POST /files:batch': () => [200, {}], 'POST /stop': () => [500, { code: 'stop_failed' }] }));
  const result = await run(['fictional-sprite', 'wake'], { SPRITES_URL: url });
  assert.equal(result.code, 0, result.stderr);
  assert.match(result.stderr, /^sprites-bridge: relay key written on fictional-sprite, but stopping it to load it failed \(500 stop_failed\); it loads at its next start$/m);
  assert.equal(calls.filter(call => call === 'POST /start').length, 1, calls.join(', '));
});

test('a wake with guest files of a Sprite someone else started still checks them', async t => {
  const { calls, url } = await platform(t, sprite(1, { state: 'starting', 'GET /health': () => [200, { entrypoint: 'running' }], 'GET /': (() => {
    let looks = 0;
    return () => [200, { name: 'fictional-sprite', state: looks++ ? 'running' : 'starting', ip: '127.0.0.1', port: 1, image: IMAGE }];
  })() }));
  const result = await run(['fictional-sprite', 'wake', '--guest-files'], { SPRITES_URL: url });
  assert.equal(result.code, 0, result.stderr);
  assert.doesNotMatch(result.stderr, /guest files not checked/);
  assert.ok(calls.some(call => call.startsWith('GET /files')), calls.join(', '));
});

test('destroy fails when the platform refuses the delete; a Sprite already gone is fine', async t => {
  const refused = await platform(t, () => [500, { code: 'delete_failed' }]);
  const result = await run(['fictional-sprite', 'destroy'], { SPRITES_URL: refused.url });
  assert.equal(result.code, 1);
  assert.equal(result.stderr, 'sprites-bridge: deleting the sprite failed (500 delete_failed)\n');
  const gone = await platform(t, () => [404, { code: 'not_found' }]);
  assert.equal((await run(['fictional-sprite', 'destroy'], { SPRITES_URL: gone.url })).code, 0);
});

test('remake stops at a lookup or a delete the platform refuses, before making anything', async t => {
  const lookup = await platform(t, method => method === 'GET' ? [500, { code: 'lookup_failed' }] : [200, {}]);
  const looked = await run(['fictional-sprite', 'remake'], { SPRITES_URL: lookup.url });
  assert.equal(looked.code, 1);
  assert.equal(looked.stderr, 'sprites-bridge: looking up the sprite failed (500 lookup_failed)\n');
  assert.deepEqual(lookup.calls, ['GET /']);

  const deletion = await platform(t, method => method === 'DELETE' ? [500, { code: 'delete_failed' }] : [200, { mem_mib: 4096 }]);
  const deleted = await run(['fictional-sprite', 'remake'], { SPRITES_URL: deletion.url });
  assert.equal(deleted.code, 1);
  assert.equal(deleted.stderr, 'sprites-bridge: deleting the sprite failed (500 delete_failed)\n');
  assert.deepEqual(deletion.calls, ['GET /', 'DELETE /']);
});
