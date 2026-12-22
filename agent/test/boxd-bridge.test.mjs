// agent/boxd-bridge.mjs, run as computers.mjs runs it, against test/boxd-stand-in.mjs.
import assert from 'node:assert/strict';
import test from 'node:test';
import { createServer } from 'node:http';
import { createServer as createTcpServer } from 'node:net';
import { writeFile } from 'node:fs/promises';
import { spawn } from 'node:child_process';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Boxd } from '@boxd-sh/sdk';
import { boxdStandIn } from './boxd-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { absentPort } from './absent-port.mjs';

const AGENT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SCRIPT = join(AGENT, 'test', 'fixtures', 'page-title.mjs');
const EXIT_LINE = '{"jsonrpc":"2.0","method":"agent/exit"';
const GIB = 1024 ** 3;
const listen = server => new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const close = server => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); });

async function standIn(t, options = {}) {
  const api = await boxdStandIn({ root: await privateDir('boxd-machines-'), ...options });
  t.after(() => api.close());
  const env = { PATH: process.env.PATH, BOXD_BASE_URL: api.url, BOXD_API_KEY: api.token, SPRITES_IMAGE: api.image };
  // `end`: stdin ends after the input, as a screen's viewer leaving does; a desktop action's never does.
  const bridge = (args, { input, extra = {}, end = false } = {}) => new Promise(resolve => {
    const child = spawn(process.execPath, [join(AGENT, 'boxd-bridge.mjs'), ...args], { env: { ...env, ...extra }, stdio: ['pipe', 'pipe', 'pipe'] });
    let stdout = '', stderr = '';
    child.stdout.setEncoding('utf8').on('data', text => { stdout += text; });
    child.stderr.setEncoding('utf8').on('data', text => { stderr += text; });
    child.stdin.on('error', () => {});
    if (end) child.stdin.end(input); else if (input) child.stdin.write(input);
    child.on('close', code => resolve({ code, stdout, stderr, lines: stdout.split('\n').filter(Boolean) }));
  });
  return { api, bridge };
}

test('a screen script runs in a woken machine\'s browser and its page\'s title comes back', async t => {
  const page = createServer((_, response) => response.writeHead(200, { 'Content-Type': 'text/html' })
    .end('<html><head><title>The Fictional Harbour Office</title></head></html>'));
  await listen(page);
  t.after(() => close(page));
  const devtools = createServer((_, response) => response.writeHead(404).end());
  await listen(devtools);
  t.after(() => close(devtools));
  const port = String(devtools.address().port);
  const { api, bridge } = await standIn(t, {
    browserEnv: { SPRITE_SPAWN_SCRIPTS: SCRIPT, SPRITE_CDP_TOKEN: 'c'.repeat(64) }, browserArgs: ['--cdp-port', port] });

  assert.equal((await bridge(['bb-one', 'wake'])).lines[0], 'woke');
  await api.hibernate('bb-one');
  const entry = `${JSON.stringify({ command: 'node', args: [SCRIPT, `http://127.0.0.1:${page.address().port}/`], env: {} })}\n`;
  const ran = await bridge(['bb-one', 'browser', '--existing', '--woken', '--cdp-port', port, '--spawn-socket', api.spawnSocketOf('bb-one')], { input: entry });
  assert.equal(ran.code, 0, ran.stderr);
  const at = ran.stdout.lastIndexOf(EXIT_LINE);
  assert.ok(at >= 0, `ends with the spawner's exit line: ${ran.stdout}`);
  assert.equal(ran.stdout.slice(0, at).trim(), 'The Fictional Harbour Office');
  assert.equal(JSON.parse(ran.stdout.slice(at)).params.code, 0);
  assert.equal(api.machines.get('bb-one').status, 'running', 'the hibernated machine was woken for it');
});

test('a machine wakes with its files from each sleep, each its own way, from the image Rails records', async t => {
  const { api, bridge } = await standIn(t, { maxVcpu: 8 });
  assert.deepEqual((await bridge(['bb-files', 'wake'])).lines, ['woke', api.image]);
  assert.deepEqual([api.machines.get('bb-files').vcpu, api.machines.get('bb-files').memoryBytes / GIB], [1, 4], 'boxd\'s smallest, never the org default');
  const boxd = new Boxd({ baseURL: api.url, token: api.token });
  t.after(() => boxd.close?.());
  assert.equal((await boxd.machines.exec('bb-files', { command: ['sh', '-c', 'printf "kept\\n" > notes.txt'] })).exitCode, 0);
  for (const sleep of ['hibernate', 'suspend', 'stop']) {
    await api[sleep]('bb-files');
    assert.notEqual((await bridge(['bb-files', 'state'])).lines[0], 'running', sleep);
    assert.deepEqual((await bridge(['bb-files', 'wake'])).lines, ['woke', api.image], sleep);
    assert.equal((await boxd.machines.exec('bb-files', { command: ['cat', 'notes.txt'] })).stdout, 'kept\n', sleep);
  }
  for (const call of ['wakeVm', 'resumeVm', 'startVm']) assert.ok(api.log.includes(`${call} bb-files`), `${call}: ${api.log.join(', ')}`);
  assert.deepEqual((await bridge(['bb-files', 'state'])).lines, ['running', api.image]);
});

// Runaway safeguards: every machine sleeps after 900 idle seconds,
// and a machine this call made that never came up is deleted, not left running up a bill.
test('every machine is made to sleep after 900 idle seconds, --idle-stop or not', async t => {
  const { api, bridge } = await standIn(t);
  assert.equal((await bridge(['bb-plain', 'wake'])).code, 0);
  assert.equal(api.machines.get('bb-plain').created.config.srf?.autoSuspendTimeoutSecs, 900);
});

// boxd keeps no create-time env, so none is sent: the image's
// entrypoint starts no relay without a secret (agent/guest/entrypoint.sh), and
// boxd's restart policy is left as it is.
test('a machine is made with no env and no relay secret', async t => {
  const { api, bridge } = await standIn(t);
  const woke = await bridge(['bb-platform', 'wake']);
  assert.equal(woke.code, 0, woke.stderr);
  const machine = api.machines.get('bb-platform');
  assert.deepEqual(machine.env, {});
  assert.equal(machine.created.restartPolicy, '');
});

// boxd's org default leaves a machine's own web route, <machine>.<zone>, open to anyone.
test('a machine made here has its web route behind a boxd sign-in, set once it is ready', async t => {
  const { api, bridge } = await standIn(t);
  api.firstStarts.set('bb-signed', 2);   // pending at its first lookup, as a first start pulling its image is
  assert.equal((await bridge(['bb-signed', 'wake'])).code, 0);
  assert.equal(api.machines.get('bb-signed').defaultRouteAuth, 'on');
  assert.equal(api.machines.get('bb-signed').routeAuthSetWhile, 'running', `once ready: ${api.log.join(', ')}`);
});

// Only the 480 s first-start miss deletes; a sign-in that fails says so loudly and keeps the machine.
test('a machine made here whose web route stays public, or whose sign-in is refused, fails loudly and is kept', async t => {
  const open = await standIn(t, { signInUnsupported: true });
  const tried = await open.bridge(['bb-open', 'wake']);
  assert.deepEqual([tried.code, tried.stderr], [1, 'boxd-bridge: boxd machine bb-open\'s web route is still public after asking for a boxd sign-in\n']);
  assert.ok(open.api.machines.has('bb-open') && !open.api.log.some(call => call.startsWith('destroyVm')), open.api.log.join(', '));
  const { api, bridge } = await standIn(t);
  api.proxyAuthRefused.add('bb-refused');
  const refused = await bridge(['bb-refused', 'wake']);
  assert.equal(refused.code, 1);
  assert.match(refused.stderr, /^boxd-bridge: .*boxd could not set the sign-in just now\n$/);
  assert.ok(api.machines.has('bb-refused') && !api.log.some(call => call.startsWith('destroyVm')), api.log.join(', '));
});

test('a machine already there has its web route put behind a boxd sign-in when woken, asleep or running', async t => {
  const { api, bridge } = await standIn(t);
  await api.seed('bb-old-asleep', { status: 'suspended', bootTimeMs: 1500 });
  await api.seed('bb-old-awake', { status: 'running', bootTimeMs: 1500 });
  for (const name of ['bb-old-asleep', 'bb-old-awake']) {
    assert.equal((await bridge([name, 'wake'])).code, 0, name);
    assert.equal(api.machines.get(name).defaultRouteAuth, 'on', name);
  }
  // One that stays public fails by name, and is never deleted: an earlier turn made it.
  const open = await standIn(t, { signInUnsupported: true });
  await open.api.seed('bb-old-open', { status: 'running', bootTimeMs: 1500 });
  const tried = await open.bridge(['bb-old-open', 'wake']);
  assert.deepEqual([tried.code, tried.stderr], [1, 'boxd-bridge: boxd machine bb-old-open\'s web route is still public after asking for a boxd sign-in\n']);
  assert.ok(open.api.machines.has('bb-old-open') && !open.api.log.some(call => call.startsWith('destroyVm')), open.api.log.join(', '));
});

// With idleIgnoreOutbound on, only connections opened TO a machine reset its idle clock, never
// its own outbound traffic, such as its screen's browser (@boxd-sh/sdk machines.d.ts).
test('every machine has its own outbound traffic not count as activity, one made here and one already there', async t => {
  const { api, bridge } = await standIn(t);
  assert.equal((await bridge(['bb-outbound', 'wake'])).code, 0);
  assert.equal(api.machines.get('bb-outbound').created.config?.idleIgnoreOutbound, true, 'asked at create');
  await api.seed('bb-out-asleep', { status: 'hibernated', bootTimeMs: 1500 });
  await api.seed('bb-out-awake', { status: 'running', bootTimeMs: 1500 });
  for (const name of ['bb-outbound', 'bb-out-asleep', 'bb-out-awake']) {
    if (name !== 'bb-outbound') assert.equal((await bridge([name, 'wake'])).code, 0, name);
    assert.equal(api.machines.get(name).idleIgnoreOutbound, true, name);
  }
});

test('every machine already there is set to sleep after 900 idle seconds when woken, asleep or running', async t => {
  const { api, bridge } = await standIn(t);
  await api.seed('bb-asleep', { status: 'hibernated', bootTimeMs: 1500 });
  await api.seed('bb-awake', { status: 'running', bootTimeMs: 1500 });
  for (const name of ['bb-asleep', 'bb-awake']) {
    assert.equal((await bridge([name, 'wake'])).code, 0, name);
    assert.equal(api.machines.get(name).autoSuspendTimeoutSecs, 900, name);
    assert.equal(api.machines.get(name).status, 'running', name);
  }
  const browsed = await standIn(t, { machineEnv: { PATH: '/nonexistent' } });
  await browsed.api.seed('bb-browsed', { status: 'running', bootTimeMs: 1500 });
  await browsed.bridge(['bb-browsed', 'browser', '--existing'], { input: '{}\n' });
  assert.equal(browsed.api.machines.get('bb-browsed').autoSuspendTimeoutSecs, 900, 'browser wakes it the same way');
});

test('a sprites-style size makes the smallest boxd size that holds it, still sleeping when idle', async t => {
  const { api, bridge } = await standIn(t);
  assert.equal((await bridge(['bb-sized', 'wake', '--size', '2,2048,16384', '--idle-stop'])).code, 0);
  const machine = api.machines.get('bb-sized');
  assert.deepEqual([machine.vcpu, machine.memoryBytes / GIB, machine.diskBytes / GIB], [2, 8, 16]);
  assert.equal(machine.created.config.srf?.autoSuspendTimeoutSecs, 900);
});

test('a failed or destroyed machine is refused at once with the reason, never waited on', async t => {
  const { api, bridge } = await standIn(t);
  for (const ending of ['failed', 'destroyed']) {
    const name = `bb-${ending}`;
    assert.equal((await bridge([name, 'wake'])).code, 0);
    await api.stop(name);
    api.machines.get(name).status = ending;
    for (const args of [['wake'], ['browser', '--existing']]) {
      const seen = api.log.length, began = Date.now();
      const tried = await bridge([name, ...args], { input: '{}\n' });
      assert.equal(tried.stderr, `boxd-bridge: ${name} is ${ending}\n`, `${ending} ${args[0]}`);
      assert.equal(tried.code, 1);
      assert.ok(Date.now() - began < 5000, `${ending} ${args[0]}: answered at once`);
      assert.deepEqual(api.log.slice(seen), [`getVm ${name}`], `${ending} ${args[0]}: only looked up`);
    }
  }
});

test('only the boxd key is used, and an error that quotes it never shows it', async t => {
  const { api, bridge } = await standIn(t, { echoRefused: true });
  const key = 'boxd-key-that-must-never-be-printed-' + '0'.repeat(16), token = 'boxd-token-never-used-' + '1'.repeat(16);
  const refused = await bridge(['bb-quiet', 'state'], { extra: { BOXD_TOKEN: token, BOXD_API_KEY: key } });
  assert.equal(refused.code, 1);
  assert.match(refused.stderr, /^boxd-bridge: /);
  assert.ok(api.log.length > 0, 'boxd was asked, and refused');
  for (const secret of [key, token]) assert.ok(!refused.stderr.includes(secret) && !refused.stdout.includes(secret), refused.stderr);
  const tokenOnly = await bridge(['bb-quiet', 'state'], { extra: { BOXD_TOKEN: api.token, BOXD_API_KEY: '' } });
  assert.deepEqual([tokenOnly.code, tokenOnly.stderr], [1, 'boxd-bridge: BOXD_API_KEY is not set\n'], 'a token alone is never used');
});

test('--existing never makes a machine, and a bad serve token reaches nothing', async t => {
  const { api, bridge } = await standIn(t);
  for (const args of [['wake', '--existing'], ['browser', '--existing']]) {
    const tried = await bridge(['bb-none', ...args], { input: '{}\n' });
    assert.deepEqual([tried.code, tried.stderr], [1, 'boxd-bridge: bb-none does not exist\n'], args.join(' '));
  }
  assert.ok(!api.log.some(call => call.startsWith('createVm')), api.log.join(', '));
  const seen = api.log.length;
  assert.equal((await bridge(['bb-none', 'serve', '--token', 'not-hex; true'])).code, 1);
  assert.equal(api.log.length, seen, 'refused before boxd was asked');
});

// Only the tests pass either: DevTools' port and the spawner's socket in a stand-in machine.
test('--cdp-port takes a port and --spawn-socket an absolute path, each once, before boxd is asked anything', async t => {
  const { api, bridge } = await standIn(t);
  for (const [flag, values, needs] of [['--cdp-port', ['', '0', '65536', '9222x', '-1'], 'a port'],
    ['--spawn-socket', ['', 'relative.sock', '/run/a b.sock'], 'an absolute path']]) {
    for (const value of values) {
      const tried = await bridge(['bb-tuned', 'state', flag, value]);
      assert.deepEqual([tried.code, tried.stderr], [1, `boxd-bridge: ${flag} needs ${needs}\n`], `${flag} ${JSON.stringify(value)}`);
    }
  }
  const twice = await bridge(['bb-tuned', 'state', '--cdp-port', '9222', '--cdp-port', '9223']);
  assert.deepEqual([twice.code, twice.stderr], [1, 'boxd-bridge: --cdp-port is given twice\n'], 'given twice');
  assert.deepEqual(api.log, [], 'boxd was asked nothing');
});

// A machine whose node can't run: neither the readiness probe nor the pipe to its spawner starts.
test('a probe or pipe that cannot run is a failure, never a success', async t => {
  const { bridge } = await standIn(t, { machineEnv: { PATH: '/nonexistent' } });
  assert.equal((await bridge(['bb-broken', 'wake'])).code, 0);
  const probed = await bridge(['bb-broken', 'browser', '--existing', '--woken'], { input: '{}\n' });
  assert.equal(probed.code, 4);
  assert.match(probed.stderr, /could not be checked \(the readiness probe did not run\)/);
  const piped = await bridge(['bb-broken', 'browser', '--existing'], { input: '{}\n' });
  assert.equal(piped.code, 1);
  assert.match(piped.stderr, /^boxd-bridge: the pipe to the screen's spawner exited 127/m);
});

test('on a machine just woken, a browser that never answers exits 4, saying so', async t => {
  const silent = String(await absentPort('boxd wake browser'));
  const { bridge } = await standIn(t);
  assert.equal((await bridge(['bb-cold', 'wake'])).code, 0);
  const ran = await bridge(['bb-cold', 'browser', '--existing', '--woken', '--cdp-port', silent], { input: '{}\n' });
  assert.equal(ran.code, 4, ran.stderr);
  assert.match(ran.stderr.trim().split('\n').pop(), /^The screen's browser did not start within 20 s\.$/);
});

// The bridge's clock runs 100 times faster (fixtures/fast-clock.mjs): each of the SDK's half-second polls is 50 s.
const fast = { extra: { NODE_OPTIONS: `--import ${join(AGENT, 'test', 'fixtures', 'fast-clock.mjs')}`, FAST_CLOCK_SCALE: '100' } };

test('a machine that has never booted is waited for past 90 s, whether made now or by an earlier turn', async t => {
  const { api, bridge } = await standIn(t);
  // Pending for its first three lookups: about 150 s on the bridge's clock.
  api.firstStarts.set('bb-first', 4);
  const made = await bridge(['bb-first', 'wake'], fast);
  assert.equal(made.code, 0, made.stderr);
  assert.deepEqual(made.lines, ['woke', api.image]);
  assert.equal(api.log.filter(call => call === 'createVm bb-first').length, 1);

  await api.seed('bb-earlier', { status: 'pending', bootTimeMs: 0, pendingPolls: 4 });
  const waited = await bridge(['bb-earlier', 'wake'], fast);
  assert.equal(waited.code, 0, waited.stderr);
  assert.equal(api.machines.get('bb-earlier').status, 'running');
  assert.ok(!api.log.includes('createVm bb-earlier'), api.log.join(', '));
});

test('a machine that has booted before and stays pending past 90 s fails once, naming it and its state', async t => {
  const { api, bridge } = await standIn(t);
  await api.seed('bb-stuck', { status: 'pending', bootTimeMs: 1500, id: 'vm-0f3a' });
  const tried = await bridge(['bb-stuck', 'wake'], fast);
  assert.equal(tried.code, 1);
  // boxd's id for it, from the lookup after the wait.
  assert.match(tried.stderr, /^boxd-bridge: boxd machine vm-0f3a was still pending when its 90 s wait ended \(it has booted before\)/);
  assert.ok(!api.log.some(call => call.startsWith('createVm')), api.log.join(', '));
  // The lookup before it, the SDK's polls (two on this clock), and the one after.
  assert.ok(api.log.filter(call => call === 'getVm bb-stuck').length <= 5, api.log.join(', '));
});

test('a first start still pending at 480 s fails once, saying it was its first start', async t => {
  const { api, bridge } = await standIn(t);
  await api.seed('bb-never', { status: 'pending', bootTimeMs: 0 });
  const tried = await bridge(['bb-never', 'wake'], fast);
  assert.equal(tried.code, 1);
  assert.match(tried.stderr, /^boxd-bridge: boxd machine bb-never was still pending when its 480 s wait ended \(its first start\)/);
});

test('a machine made by this call that misses its 480 s first start is deleted, and the miss still said', async t => {
  const { api, bridge } = await standIn(t);
  api.firstStarts.set('bb-made', Infinity);   // pending at every lookup: never comes up
  const tried = await bridge(['bb-made', 'wake'], fast);
  assert.equal(tried.code, 1);
  assert.match(tried.stderr, /^boxd-bridge: boxd machine bb-made was still pending when its 480 s wait ended \(its first start\)/);
  assert.match(tried.stderr, /it was made for this call, so it is deleted\n$/);
  assert.ok(api.log.includes('destroyVm bb-made'), api.log.join(', '));
  assert.ok(!api.machines.has('bb-made'), 'the machine this call made is gone');

  // A delete boxd refuses is said after the miss, never in its place.
  api.firstStarts.set('bb-stays', Infinity);
  api.destroyRefused.add('bb-stays');
  const kept = await bridge(['bb-stays', 'wake'], fast);
  assert.equal(kept.code, 1);
  assert.match(kept.stderr, /^boxd-bridge: boxd machine bb-stays was still pending when its 480 s wait ended \(its first start\)/);
  assert.match(kept.stderr, /it was made for this call, but deleting it failed: .*could not delete it just now\n$/);
});

test('a machine an earlier turn made is never deleted when its wait is missed', async t => {
  const { api, bridge } = await standIn(t);
  await api.seed('bb-kept', { status: 'pending', bootTimeMs: 0 });
  await api.seed('bb-kept-warm', { status: 'pending', bootTimeMs: 1500 });
  for (const name of ['bb-kept', 'bb-kept-warm']) {
    const tried = await bridge([name, 'wake'], fast);
    assert.equal(tried.code, 1, name);
    assert.match(tried.stderr, new RegExp(`^boxd-bridge: boxd machine ${name} was still pending`), name);
    assert.ok(!tried.stderr.includes('deleted'), tried.stderr);
    assert.ok(!api.log.some(call => call.startsWith('destroyVm')), api.log.join(', '));
    assert.ok(api.machines.has(name), name);
  }
});

test('a missed wait whose lookup after is refused, or finds nothing, still fails by name', async t => {
  const { api, bridge } = await standIn(t);
  // Running at the wait's first lookup, then exec never answers; the lookup after the 90 s is the third.
  for (const vanish of [false, true]) {
    const name = vanish ? 'bb-gone' : 'bb-hidden';
    await api.seed(name, { status: 'pending', bootTimeMs: 1500, pendingPolls: 2, execRefused: true, lookups: 2, vanish, id: 'vm-never-shown' });
    const tried = await bridge([name, 'wake'], fast);
    assert.equal(tried.code, 1);
    assert.match(tried.stderr, new RegExp(`^boxd-bridge: boxd machine ${name} was still not readable when its 90 s wait ended \\(it has booted before\\): machine ${name} reached 'running' but exec did not succeed`));
  }
});

test('a running machine is not waited for', async t => {
  const { api, bridge } = await standIn(t);
  await api.seed('bb-up', { status: 'running', bootTimeMs: 1500 });
  assert.deepEqual((await bridge(['bb-up', 'wake'])).lines, [api.image]);
  assert.deepEqual(api.log, ['getVm bb-up', 'setAutoSuspendTimeout bb-up', 'setIdleIgnoreOutbound bb-up', 'setProxyAuth bb-up']);
});

// The screen and the desktop, over the SDK's streaming exec only: no route or
// port of the machine's is opened. The stand-in's exec runs on this host, so
// its 127.0.0.1 is the test's; --screen-port, --desk-port and --desk-token
// point the bridge at the test's own websockify and desktop server.
test('screen pipes bytes both ways to the screen\'s websockify, and ends when the viewer leaves', async t => {
  const websockify = createTcpServer(socket => {
    let got = '';
    socket.setEncoding('utf8').on('data', text => { got += text; });
    socket.on('end', () => socket.end(`got:${got}`));
  });
  await listen(websockify);
  t.after(() => close(websockify));
  const { api, bridge } = await standIn(t);
  await api.seed('bb-screen', { status: 'running', bootTimeMs: 1500 });
  const viewed = await bridge(['bb-screen', 'screen', '--existing', '--screen-port', String(websockify.address().port)], { input: 'RFB 003.008\n', end: true });
  assert.deepEqual([viewed.code, viewed.stdout, viewed.stderr], [0, 'got:RFB 003.008\n', '']);
  assert.ok(api.log.some(call => call.startsWith('exec bb-screen')), api.log.join(', '));
  assert.ok(!api.log.some(call => /proxy|expose/i.test(call) && !call.startsWith('setProxyAuth')), `no route or port opened: ${api.log.join(', ')}`);
});

test('a screen whose websockify is not there fails by name', async t => {
  const port = String(await absentPort('boxd screen'));
  const { api, bridge } = await standIn(t);
  await api.seed('bb-noscreen', { status: 'running', bootTimeMs: 1500 });
  const tried = await bridge(['bb-noscreen', 'screen', '--screen-port', port], { input: '', end: true });
  assert.equal(tried.code, 1);
  assert.match(tried.stderr, /^boxd-bridge: the pipe to the screen exited 1: the screen is not answering: ECONNREFUSED\n$/);
});

async function deskServer(t, answer = '{"ok":true,"screenshot":"c2hvdA=="}\n') {
  const asked = [];
  const server = createServer((request, response) => {
    let body = '';
    request.setEncoding('utf8').on('data', text => { body += text; });
    request.on('end', () => {
      asked.push({ method: request.method, url: request.url, authorization: request.headers.authorization, type: request.headers['content-type'], body });
      response.writeHead(200, { 'Content-Type': 'application/json' }).end(answer);
    });
  });
  await listen(server);
  t.after(() => close(server));
  return { asked, port: String(server.address().port) };
}

test('desk posts one action to the desktop server with the machine\'s own bearer, and its answer comes back', async t => {
  const desk = await deskServer(t);
  const dir = await privateDir('boxd-desk-');
  const token = 'd'.repeat(64), tokenFile = join(dir, 'token');
  await writeFile(tokenFile, `${token}\n`, { mode: 0o600 });
  const { api, bridge } = await standIn(t);
  await api.seed('bb-desk', { status: 'running', bootTimeMs: 1500 });
  const action = '{"action":"click","x":10,"y":20}';
  // As computers.mjs sends it: one line, stdin left open.
  const done = await bridge(['bb-desk', 'desk', '--existing', '--desk-port', desk.port, '--desk-token', tokenFile], { input: `${action}\n` });
  assert.deepEqual([done.code, done.stdout, done.stderr], [0, '{"ok":true,"screenshot":"c2hvdA=="}\n', '']);
  assert.deepEqual(desk.asked, [{ method: 'POST', url: '/action', authorization: `Bearer ${token}`, type: 'application/json', body: action }]);
  assert.ok(!done.stdout.includes(token) && !done.stderr.includes(token), 'the bearer stays in the machine');
});

test('a desk action with no desktop server, or no bearer, answers that the screen is not running', async t => {
  const silent = String(await absentPort('boxd desk server'));
  const desk = await deskServer(t);
  const dir = await privateDir('boxd-desk-');
  const tokenFile = join(dir, 'token');
  await writeFile(tokenFile, 'e'.repeat(64), { mode: 0o600 });
  const { api, bridge } = await standIn(t);
  await api.seed('bb-nodesk', { status: 'running', bootTimeMs: 1500 });
  const notRunning = '{"ok":false,"error":"The screen is not running."}\n';
  const noServer = await bridge(['bb-nodesk', 'desk', '--desk-port', silent, '--desk-token', tokenFile], { input: '{"action":"screenshot"}\n' });
  assert.deepEqual([noServer.code, noServer.stdout], [0, notRunning], noServer.stderr);
  const noToken = await bridge(['bb-nodesk', 'desk', '--desk-port', desk.port, '--desk-token', join(dir, 'missing')], { input: '{"action":"screenshot"}\n' });
  assert.deepEqual([noToken.code, noToken.stdout], [0, notRunning], noToken.stderr);
  // Why is said, never swallowed: a bearer the exec's user can't read shows as EACCES.
  assert.equal(noToken.stderr, 'boxd-bridge: the desktop bearer could not be read: ENOENT\n');
  assert.deepEqual(desk.asked, [], 'nothing posted without the bearer');
});

test('on a machine just woken, a desk action waits for the screen\'s browser, and posts nothing without it', async t => {
  const silent = String(await absentPort('boxd desk browser'));
  const desk = await deskServer(t);
  const { api, bridge } = await standIn(t);
  await api.seed('bb-deskcold', { status: 'hibernated', bootTimeMs: 1500 });
  const ran = await bridge(['bb-deskcold', 'desk', '--existing', '--cdp-port', silent, '--desk-port', desk.port], { input: '{"action":"screenshot"}\n' });
  assert.equal(ran.code, 4, ran.stderr);
  assert.match(ran.stderr.trim().split('\n').pop(), /^The screen's browser did not start within 20 s\.$/);
  assert.deepEqual(desk.asked, []);
});

test('screen takes only --existing and desk only --existing and --woken', async t => {
  const { api, bridge } = await standIn(t);
  for (const args of [['screen', '--woken'], ['screen', '--size', '1,4096,1024'], ['desk', '--idle-stop']]) {
    const tried = await bridge(['bb-args', ...args], { input: '', end: true });
    assert.equal(tried.code, 1, args.join(' '));
    assert.match(tried.stderr, /^boxd-bridge: usage: /, args.join(' '));
  }
  assert.deepEqual(api.log, [], 'refused before boxd was asked');
});
