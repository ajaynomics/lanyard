// agent/boxd-bridge.mjs, run as computers.mjs runs it, against test/boxd-stand-in.mjs.
import assert from 'node:assert/strict';
import test from 'node:test';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { createServer as createTcpServer } from 'node:net';
import { rm, writeFile } from 'node:fs/promises';
import { spawn } from 'node:child_process';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Boxd, ConflictError } from '@boxd-sh/sdk';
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

// A newly created machine whose default web route does not confirm sign-in
// at creation is deleted immediately before anything of a customer's is on it; a later setProxyAuth refusal keeps it.
test('a machine made here whose web route stays public is deleted at creation, while a post-ready sign-in refusal is kept', async t => {
  const open = await standIn(t, { signInUnsupported: true });
  const tried = await open.bridge(['bb-open', 'wake']);
  assert.equal(tried.code, 1);
  assert.match(tried.stderr, /^boxd-bridge: boxd machine bb-open's default web route did not confirm a boxd sign-in at creation; it was made for this call, so it is deleted\n$/);
  assert.ok(!open.api.machines.has('bb-open') && open.api.log.includes('destroyVm bb-open'), open.api.log.join(', '));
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
      assert.deepEqual(api.log.slice(seen), ['listRegions', `getVm ${name}`], `${ending} ${args[0]}: only looked up`);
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
  assert.deepEqual(api.log, ['listRegions', 'getVm bb-up', 'setAutoSuspendTimeout bb-up', 'setIdleIgnoreOutbound bb-up', 'setProxyAuth bb-up']);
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

test('every boxd machine is created isolated in Frankfurt, never left to a default region or BOXD_REGION', async t => {
  const fra = await boxdStandIn({ root: await privateDir('boxd-fra-'), region: 'fra' });
  t.after(() => fra.close());
  const { api: nyc, bridge } = await standIn(t, {
    region: 'nyc',
    regions: nycUrl => [
      { id: 'nyc', name: 'New York', zone: 'nyc.boxd.sh', apiEndpoint: nycUrl, home: true, orgState: 'enabled' },
      { id: 'fra', name: 'Frankfurt', zone: 'boxd.sh', apiEndpoint: fra.url, home: false, orgState: 'enabled' }
    ]
  });
  const woke = await bridge(['bb-iso-fra', 'wake'], { extra: { BOXD_REGION: 'nyc' } });
  assert.equal(woke.code, 0, woke.stderr);
  assert.equal(nyc.machines.has('bb-iso-fra'), false, 'never created in the home or BOXD_REGION default');
  assert.ok(!nyc.log.some(call => call.startsWith('createVm')), nyc.log.join(', '));
  const machine = fra.machines.get('bb-iso-fra');
  assert.ok(machine, `created in Frankfurt: nyc=${nyc.log.join(', ')} fra=${fra.log.join(', ')}`);
  assert.equal(machine.created.isolated, true, 'asked boxd for isolated: true on create');
  assert.equal(machine.isolated, true);
});

test('boxd-bridge refuses when Frankfurt is unavailable instead of falling back to the default region', async t => {
  const { api, bridge } = await standIn(t, {
    region: 'nyc',
    regions: nycUrl => [{ id: 'nyc', name: 'New York', zone: 'nyc.boxd.sh', apiEndpoint: nycUrl, home: true, orgState: 'enabled' }]
  });
  const tried = await bridge(['bb-no-fra', 'wake']);
  assert.equal(tried.code, 1);
  assert.match(tried.stderr, /^boxd-bridge: .*no region "fra"/);
  assert.equal(api.machines.has('bb-no-fra'), false);
  assert.ok(!api.log.some(call => call.startsWith('createVm')), api.log.join(', '));
});

test('a new machine whose create response ignores or does not confirm isolation is refused and never deleted or replaced', async t => {
  const ignored = await standIn(t, { ignoreIsolated: true });
  for (const [name, args] of [['bb-ign-wake', ['wake']], ['bb-ign-browser', ['browser']], ['bb-ign-screen', ['screen']], ['bb-ign-desk', ['desk']]]) {
    const tried = await ignored.bridge([name, ...args], { input: '{}\n', end: args[0] === 'screen', ...fast });
    assert.equal(tried.code, 1, args[0]);
    assert.match(tried.stderr, new RegExp(`^boxd-bridge: boxd machine ${name} is not isolated`), args[0]);
    assert.ok(ignored.api.machines.has(name), `${args[0]}: never deleted`);
    assert.equal(ignored.api.log.filter(call => call === `createVm ${name}`).length, 1, `${args[0]}: never replaced`);
    assert.ok(!ignored.api.log.some(call => call === `destroyVm ${name}`), `${args[0]}: ${ignored.api.log.join(', ')}`);
    assert.ok(!ignored.api.log.some(call => call.startsWith(`exec ${name}`)), `${args[0]}: never used`);
    assert.ok(!ignored.api.log.some(call => call === `setProxyAuth ${name}`), `${args[0]}: stopped before use`);
  }

  const omitted = await standIn(t, { omitIsolated: true });
  const omitTried = await omitted.bridge(['bb-omit-new', 'wake']);
  assert.equal(omitTried.code, 1);
  assert.match(omitTried.stderr, /^boxd-bridge: boxd machine bb-omit-new is not isolated/);
  assert.ok(omitted.api.machines.has('bb-omit-new'), 'never deleted');
  assert.ok(!omitted.api.log.some(call => call.startsWith('destroyVm')), omitted.api.log.join(', '));
  assert.ok(!omitted.api.log.some(call => call.startsWith('exec bb-omit-new')), omitted.api.log.join(', '));

  // Follow-up getVm fails right after createVm, so the SDK falls back to a partial machine without confirming isolated.
  const unconfirmed = await standIn(t);
  unconfirmed.api.createLookupRefused.add('bb-unconfirmed');
  const unconfTried = await unconfirmed.bridge(['bb-unconfirmed', 'wake']);
  assert.equal(unconfTried.code, 1);
  assert.match(unconfTried.stderr, /^boxd-bridge: boxd machine bb-unconfirmed is not isolated/);
  assert.ok(unconfirmed.api.machines.has('bb-unconfirmed'), 'never deleted');
  assert.ok(!unconfirmed.api.log.some(call => call.startsWith('destroyVm')), unconfirmed.api.log.join(', '));
  assert.ok(!unconfirmed.api.log.some(call => call.startsWith('exec bb-unconfirmed')), unconfirmed.api.log.join(', '));
});

test('a new machine that drops isolation by the time it is ready is refused and never deleted or replaced', async t => {
  const { api, bridge } = await standIn(t);
  api.firstStarts.set('bb-flip', 2);
  api.dropIsolatedOnBoot.add('bb-flip');
  const tried = await bridge(['bb-flip', 'wake'], fast);
  assert.equal(tried.code, 1);
  assert.match(tried.stderr, /^boxd-bridge: boxd machine bb-flip is not isolated/);
  assert.ok(api.machines.has('bb-flip'), 'never deleted');
  assert.ok(!api.log.some(call => call.startsWith('destroyVm')), api.log.join(', '));
  assert.ok(!api.log.some(call => call === 'setProxyAuth bb-flip'), api.log.join(', '));
});

test('an existing non-isolated machine is refused before starting or using across every state and mode, and never deleted or replaced', async t => {
  const { api, bridge } = await standIn(t);
  const token = 'a'.repeat(32);
  for (const state of ['stopped', 'suspended', 'hibernated', 'running', 'pending']) {
    const name = `bb-uniso-${state}`;
    await api.seed(name, { status: state, bootTimeMs: 1500, isolated: false });
    const modes = [
      ['wake'],
      ['wake', '--existing'],
      ['browser', '--existing'],
      ['screen', '--existing'],
      ['desk', '--existing'],
      ['serve', '--token', token]
    ];
    for (const args of modes) {
      const seen = api.log.length;
      const tried = await bridge([name, ...args], { input: '{}\n', end: args[0] === 'screen', ...(state === 'pending' ? fast : {}) });
      assert.equal(tried.code, 1, `${state} ${args.join(' ')}`);
      assert.match(tried.stderr, new RegExp(`^boxd-bridge: boxd machine ${name} is not isolated`), `${state} ${args.join(' ')}`);
      assert.ok(api.machines.has(name), `${state} ${args.join(' ')}: never deleted`);
      assert.equal(api.machines.get(name).status, state, `${state} ${args.join(' ')}: never started, resumed, or woken`);
      const after = api.log.slice(seen);
      for (const forbidden of ['startVm', 'resumeVm', 'wakeVm', 'createVm', 'destroyVm', 'exec', 'setAutoSuspendTimeout', 'setIdleIgnoreOutbound', 'setProxyAuth']) {
        assert.ok(!after.some(call => call.startsWith(forbidden)), `${state} ${args.join(' ')} ran ${forbidden}: ${after.join(', ')}`);
      }
    }
  }

  // Missing isolated confirmation in boxd's answer is treated as not isolated too.
  const omitted = await standIn(t, { omitIsolated: true });
  for (const state of ['stopped', 'running']) {
    const name = `bb-omit-${state}`;
    await omitted.api.seed(name, { status: state, bootTimeMs: 1500, isolated: true });
    const seen = omitted.api.log.length;
    const tried = await omitted.bridge([name, state === 'stopped' ? 'wake' : 'serve', ...(state === 'stopped' ? [] : ['--token', token])]);
    assert.equal(tried.code, 1, state);
    assert.match(tried.stderr, new RegExp(`^boxd-bridge: boxd machine ${name} is not isolated`), state);
    assert.equal(omitted.api.machines.get(name).status, state, `${state}: untouched`);
    const after = omitted.api.log.slice(seen);
    assert.ok(!after.some(call => /^(startVm|resumeVm|wakeVm|createVm|destroyVm|exec) /.test(call)), `${state}: ${after.join(', ')}`);
  }
});

test('an existing machine whose reported region is not fra is refused before starting or using, and never deleted or replaced', async t => {
  const { api, bridge } = await standIn(t);
  await api.seed('bb-wrong-reg', { status: 'stopped', bootTimeMs: 1500, isolated: true, region: 'nyc' });
  for (const args of [['wake'], ['serve', '--token', 'b'.repeat(32)]]) {
    const seen = api.log.length;
    const tried = await bridge(['bb-wrong-reg', ...args]);
    assert.equal(tried.code, 1, args[0]);
    assert.match(tried.stderr, /^boxd-bridge: boxd machine bb-wrong-reg is in region nyc, not fra/, args[0]);
    assert.equal(api.machines.get('bb-wrong-reg').status, 'stopped', `${args[0]}: never started`);
    assert.ok(api.machines.has('bb-wrong-reg'), `${args[0]}: never deleted`);
    const after = api.log.slice(seen);
    assert.ok(!after.some(call => /^(startVm|resumeVm|wakeVm|createVm|destroyVm|exec) /.test(call)), `${args[0]}: ${after.join(', ')}`);
  }
});

test('every boxd machine is created with SSH disabled, and one with SSH enabled or unconfirmed is refused without starting, deleting, or replacing it', async t => {
  const { api, bridge } = await standIn(t);
  const created = await bridge(['bb-no-ssh', 'wake']);
  assert.equal(created.code, 0, created.stderr);
  assert.equal(api.machines.get('bb-no-ssh').created.config?.network?.ssh, false, 'asked boxd for ssh: false on create');
  assert.equal(api.machines.get('bb-no-ssh').sshDisabled, true);

  const ignored = await standIn(t, { ignoreSshOff: true });
  const ignTried = await ignored.bridge(['bb-ssh-ign', 'wake']);
  assert.equal(ignTried.code, 1);
  assert.match(ignTried.stderr, /^boxd-bridge: boxd machine bb-ssh-ign has SSH enabled/);
  assert.ok(ignored.api.machines.has('bb-ssh-ign'), 'never deleted');
  assert.ok(!ignored.api.log.some(call => call.startsWith('destroyVm')), ignored.api.log.join(', '));
  assert.ok(!ignored.api.log.some(call => call.startsWith('exec bb-ssh-ign')), ignored.api.log.join(', '));

  const omitted = await standIn(t, { omitSshDisabled: true });
  const omitTried = await omitted.bridge(['bb-ssh-omit', 'wake']);
  assert.equal(omitTried.code, 1);
  assert.match(omitTried.stderr, /^boxd-bridge: boxd machine bb-ssh-omit has SSH enabled/);
  assert.ok(omitted.api.machines.has('bb-ssh-omit'), 'never deleted');
  assert.ok(!omitted.api.log.some(call => call.startsWith('destroyVm')), omitted.api.log.join(', '));

  const token = 'c'.repeat(32);
  for (const state of ['stopped', 'suspended', 'hibernated', 'running']) {
    const name = `bb-ssh-${state}`;
    await api.seed(name, { status: state, bootTimeMs: 1500, isolated: true, sshDisabled: false });
    for (const args of [['wake'], ['browser', '--existing'], ['screen', '--existing'], ['desk', '--existing'], ['serve', '--token', token]]) {
      const seen = api.log.length;
      const tried = await bridge([name, ...args], { input: '{}\n', end: args[0] === 'screen' });
      assert.equal(tried.code, 1, `${state} ${args.join(' ')}`);
      assert.match(tried.stderr, new RegExp(`^boxd-bridge: boxd machine ${name} has SSH enabled`), `${state} ${args.join(' ')}`);
      assert.equal(api.machines.get(name).status, state, `${state} ${args.join(' ')}: never started`);
      assert.ok(api.machines.has(name), `${state} ${args.join(' ')}: never deleted`);
      const after = api.log.slice(seen);
      assert.ok(!after.some(call => /^(startVm|resumeVm|wakeVm|createVm|destroyVm|exec|setProxyAuth) /.test(call)), `${state} ${args.join(' ')}: ${after.join(', ')}`);
    }
  }
});

test('an isolated boxd machine attached to any named network is refused before starting or using, and never deleted or replaced', async t => {
  const { api, bridge } = await standIn(t);
  const token = 'd'.repeat(32);
  for (const state of ['stopped', 'suspended', 'hibernated', 'running']) {
    const name = `bb-net-${state}`;
    await api.seed(name, { status: state, bootTimeMs: 1500, isolated: true, sshDisabled: true, networks: ['shared-ops'] });
    for (const args of [['wake'], ['browser', '--existing'], ['screen', '--existing'], ['desk', '--existing'], ['serve', '--token', token]]) {
      const seen = api.log.length;
      const tried = await bridge([name, ...args], { input: '{}\n', end: args[0] === 'screen' });
      assert.equal(tried.code, 1, `${state} ${args.join(' ')}`);
      assert.match(tried.stderr, new RegExp(`^boxd-bridge: boxd machine ${name} is attached to shared networks`), `${state} ${args.join(' ')}`);
      assert.equal(api.machines.get(name).status, state, `${state} ${args.join(' ')}: never started`);
      assert.ok(api.machines.has(name), `${state} ${args.join(' ')}: never deleted`);
      const after = api.log.slice(seen);
      assert.ok(!after.some(call => /^(startVm|resumeVm|wakeVm|createVm|destroyVm|exec|setProxyAuth) /.test(call)), `${state} ${args.join(' ')}: ${after.join(', ')}`);
    }
  }
});

// Real boxd refuses "@" and "" in create config.proxies with ConflictError.
test('create never sends "@" or "" as a proxy name, and boxd refuses both with ConflictError', async t => {
  const { api, bridge } = await standIn(t);
  const client = new Boxd({ baseURL: api.url, apiKey: api.token, region: 'fra' });
  t.after(() => client.close?.());
  for (const [badName, expected] of [
    ['@', /subdomain name must contain only lowercase letters, numbers, and hyphens/],
    ['', /subdomain name cannot be empty/]
  ]) {
    await assert.rejects(
      client.machines.create({ name: 'bb-bad-proxy', isolated: true, config: { proxies: [{ name: badName, auth: 'on' }] } }),
      error => error instanceof ConflictError && expected.test(error.message),
      JSON.stringify(badName)
    );
    assert.equal(api.machines.has('bb-bad-proxy'), false, `no machine created when proxy name is ${JSON.stringify(badName)}`);
  }

  const woke = await bridge(['bb-good-proxy', 'wake']);
  assert.equal(woke.code, 0, woke.stderr);
  const machine = api.machines.get('bb-good-proxy');
  assert.deepEqual(machine.created.config?.network?.proxies ?? [], [], 'no invalid proxy sent at create');
  assert.equal(machine.defaultRouteAuth, 'on', 'default web route still put behind boxd sign-in via setProxyAuth');
});

test('create requires org proxy sign-in default to be enabled, and creates no machine when it is off or missing', async t => {
  for (const [label, setting] of [['off', false], ['missing', null]]) {
    const { api, bridge } = await standIn(t, { proxyAuthDefault: setting });
    const tried = await bridge([`bb-org-auth-${label}`, 'wake']);
    assert.equal(tried.code, 1, label);
    assert.match(tried.stderr, /^boxd-bridge: boxd organization proxy sign-in default is not enabled/, label);
    assert.equal(api.machines.has(`bb-org-auth-${label}`), false, `${label}: no machine created`);
    assert.ok(!api.log.some(call => call.startsWith('createVm')), `${label}: ${api.log.join(', ')}`);
  }

  const { api, bridge } = await standIn(t, { proxyAuthDefault: true });
  const woke = await bridge(['bb-org-auth-on', 'wake']);
  assert.equal(woke.code, 0, woke.stderr);
  assert.ok(api.machines.has('bb-org-auth-on'));
  assert.ok(api.log.indexOf('getOrgProxyAuthDefault') >= 0 && api.log.indexOf('getOrgProxyAuthDefault') < api.log.indexOf('createVm bb-org-auth-on'),
    api.log.join(', '));
});

test('a newly created machine whose default proxy is public or missing is deleted immediately before use, with no create/delete loop', async t => {
  for (const [label, opts] of [['public', { proxyAuthDefault: true, defaultProxyPublic: true }], ['missing', { proxyAuthDefault: true, defaultProxyMissing: true }]]) {
    const { api, bridge } = await standIn(t, opts);
    const name = `bb-pub-${label}`;
    const tried = await bridge([name, 'wake']);
    assert.equal(tried.code, 1, label);
    assert.match(tried.stderr, new RegExp(`^boxd-bridge: boxd machine ${name}'s default web route did not confirm a boxd sign-in at creation; it was made for this call, so it is deleted\\n$`), label);
    assert.equal(api.machines.has(name), false, `${label}: newly created machine deleted`);
    assert.equal(api.log.filter(call => call === `createVm ${name}`).length, 1, `${label}: created once, no loop`);
    assert.equal(api.log.filter(call => call === `destroyVm ${name}`).length, 1, `${label}: deleted once, no loop`);
    assert.ok(!api.log.some(call => call.startsWith(`exec ${name}`)), `${label}: never used`);
  }

  // If deleting the newly created machine fails, both the refusal and the delete failure are reported.
  const { api, bridge } = await standIn(t, { proxyAuthDefault: true, defaultProxyPublic: true });
  api.destroyRefused.add('bb-pub-stuck');
  const kept = await bridge(['bb-pub-stuck', 'wake']);
  assert.equal(kept.code, 1);
  assert.match(kept.stderr, /^boxd-bridge: boxd machine bb-pub-stuck's default web route did not confirm a boxd sign-in at creation; it was made for this call, but deleting it failed:/);
  assert.ok(api.machines.has('bb-pub-stuck'));
});

const SNAPSHOT_DIGEST = 'b4ed0b467797' + 'a'.repeat(52);
const SNAPSHOT_IMAGE = `registry.example/acme/agent@sha256:${SNAPSHOT_DIGEST}`;
const SNAPSHOT_NAME = 'ajent-b4ed0b467797';

async function markerFixture() {
  const dir = await privateDir('boxd-snap-');
  const files = {
    bootId: join(dir, 'boot-id'),
    desk: join(dir, 'desk-token'),
    cdp: join(dir, 'cdp-token')
  };
  const write = async ({ bootId, desk, cdp }) => {
    if (bootId === null) await rm(files.bootId, { force: true });
    else if (bootId !== undefined) await writeFile(files.bootId, `${bootId}\n`, { mode: 0o600 });
    if (desk === null) await rm(files.desk, { force: true });
    else if (desk !== undefined) await writeFile(files.desk, `${desk}\n`, { mode: 0o600 });
    if (cdp === null) await rm(files.cdp, { force: true });
    else if (cdp !== undefined) await writeFile(files.cdp, `${cdp}\n`, { mode: 0o600 });
  };
  const flags = ['--boot-id', files.bootId, '--desk-token', files.desk, '--cdp-token', files.cdp];
  return { files, write, flags };
}

function assertNoMarkerLeaks(result, values) {
  const combined = `${result.stdout}\n${result.stderr}`;
  for (const value of values) {
    if (!value) continue;
    const digest = createHash('sha256').update(value).digest('hex');
    assert.ok(!combined.includes(value), `raw marker leaked in output: ${combined}`);
    assert.ok(!combined.includes(digest), `marker hash leaked in output: ${combined}`);
  }
}

test('snapshot helpers derive names from sha256 digests and validate BigInt and Number sizes safely', async () => {
  const probe = `
    import assert from 'node:assert/strict';
    import { snapshotNameFor, snapshotMismatch } from './boxd-bridge.mjs';
    assert.equal(snapshotNameFor('registry.example/acme/agent@sha256:B4ED0B467797abcdef0123456789'), 'ajent-b4ed0b467797');
    assert.equal(snapshotNameFor('registry.example/acme/agent:v1@sha256:0123456789ab'), 'ajent-0123456789ab');
    assert.equal(snapshotNameFor('registry.example/acme/agent:latest'), null);
    assert.equal(snapshotNameFor('registry.example/acme/agent@sha256:short'), null);
    assert.equal(snapshotNameFor('registry.example/acme/agent@sha256:zzzzzzzzzzzz'), null);
    const fourGiB = 4n * 1024n * 1024n * 1024n;
    assert.equal(snapshotMismatch({ status: 'ready', vcpu: 1, memoryBytes: 4294967296 }), null);
    assert.equal(snapshotMismatch({ status: 'ready', vcpu: 1, memoryBytes: fourGiB }), null);
    assert.equal(snapshotMismatch({ status: 'ready', vcpu: 1n, memoryBytes: fourGiB }), null);
    assert.ok(snapshotMismatch({ status: 'pending', vcpu: 1, memoryBytes: fourGiB }));
    assert.ok(snapshotMismatch({ status: 'ready', vcpu: 2, memoryBytes: fourGiB }));
    assert.ok(snapshotMismatch({ status: 'ready', vcpu: 1, memoryBytes: 8n * 1024n * 1024n * 1024n }));
    assert.ok(snapshotMismatch({ status: 'ready', vcpu: 1, memoryBytes: 4294967296.5 }));
    assert.ok(snapshotMismatch({ status: 'ready', vcpu: 1, memoryBytes: undefined }));
  `;
  const ran = await new Promise(resolve => {
    const child = spawn(process.execPath, ['--input-type=module', '-e', probe], { cwd: AGENT, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '', stderr = '';
    child.stdout.setEncoding('utf8').on('data', text => { stdout += text; });
    child.stderr.setEncoding('utf8').on('data', text => { stderr += text; });
    child.on('close', code => resolve({ code, stdout, stderr }));
  });
  assert.equal(ran.code, 0, ran.stderr);
});

test('missing default-sized machine starts from a ready 1 vCPU / 4 GiB snapshot, reboots until all 3 markers change, and finishes setup', async t => {
  const { api, bridge } = await standIn(t, { image: SNAPSHOT_IMAGE });
  const markers = await markerFixture();
  const before = { bootId: '11111111-1111-4111-8111-111111111111', desk: '1'.repeat(64), cdp: '2'.repeat(64) };
  const after = { bootId: '22222222-2222-4222-8222-222222222222', desk: '3'.repeat(64), cdp: '4'.repeat(64) };
  api.snapshots.set(SNAPSHOT_NAME, {
    status: 'ready',
    vcpu: 1,
    memoryBytes: 4 * GIB,
    image: SNAPSHOT_IMAGE,
    onCreate: () => markers.write(before)
  });
  // Simulate boxd reporting running before the reboot completes: markers change asynchronously after rebootVm returns.
  api.onReboot.set('bb-snap-ok', () => {
    setTimeout(() => { void markers.write(after); }, 60);
  });

  const woke = await bridge(['bb-snap-ok', 'wake', ...markers.flags, '--snapshot-poll-ms', '20', '--snapshot-reboot-ms', '5000', '--snapshot-budget-ms', '8000']);
  assert.equal(woke.code, 0, woke.stderr);
  assert.deepEqual(woke.lines, ['woke', SNAPSHOT_IMAGE]);
  assert.equal(woke.stderr, '');
  assertNoMarkerLeaks(woke, [...Object.values(before), ...Object.values(after)]);

  const machine = api.machines.get('bb-snap-ok');
  assert.ok(machine);
  assert.equal(machine.fromSnapshot, SNAPSHOT_NAME);
  assert.equal(machine.created.snapshot, SNAPSHOT_NAME);
  assert.equal(machine.created.isolated, true);
  assert.equal(machine.created.config?.vcpu ?? 0, 0, 'fromSnapshot omits vcpu');
  assert.equal(machine.created.config?.memoryBytes ?? 0, 0, 'fromSnapshot omits memoryBytes');
  assert.equal(machine.created.config?.diskBytes ?? 0, 0, 'fromSnapshot omits diskBytes');
  assert.equal(machine.created.config?.srf?.autoSuspendTimeoutSecs, 900);
  assert.equal(machine.created.config?.idleIgnoreOutbound, true);
  assert.equal(machine.created.config?.network?.ssh, false);
  assert.equal(machine.autoSuspendTimeoutSecs, 900);
  assert.equal(machine.idleIgnoreOutbound, true);
  assert.equal(machine.defaultRouteAuth, 'on');

  assert.ok(!api.log.includes('createVm bb-snap-ok'), `used snapshot, not image: ${api.log.join(', ')}`);
  const idxOrg = api.log.indexOf('getOrgProxyAuthDefault');
  const idxSnap = api.log.indexOf(`getSnapshot ${SNAPSHOT_NAME}`);
  const idxCreate = api.log.indexOf('createVmFromSnapshot bb-snap-ok');
  const idxProxy = api.log.indexOf('listProxies bb-snap-ok');
  const idxReboot = api.log.indexOf('rebootVm bb-snap-ok');
  const idxSuspend = api.log.indexOf('setAutoSuspendTimeout bb-snap-ok');
  const idxAuth = api.log.indexOf('setProxyAuth bb-snap-ok');
  assert.ok(idxOrg >= 0 && idxOrg < idxSnap && idxSnap < idxCreate && idxCreate < idxProxy && idxProxy < idxReboot && idxReboot < idxSuspend && idxSuspend < idxAuth,
    `call order: ${api.log.join(', ')}`);

  // Also verify browser mode carries on to the screen browser check after snapshot start.
  const page = createServer((_, response) => response.writeHead(200, { 'Content-Type': 'text/html' })
    .end('<html><head><title>Snapshot Screen Ready</title></head></html>'));
  await listen(page);
  t.after(() => close(page));
  const devtools = createServer((_, response) => response.writeHead(404).end());
  await listen(devtools);
  t.after(() => close(devtools));
  const cdpPort = String(devtools.address().port);
  const browsed = await standIn(t, {
    image: SNAPSHOT_IMAGE,
    browserEnv: { SPRITE_SPAWN_SCRIPTS: SCRIPT, SPRITE_CDP_TOKEN: 'c'.repeat(64) },
    browserArgs: ['--cdp-port', cdpPort]
  });
  const markersB = await markerFixture();
  browsed.api.snapshots.set(SNAPSHOT_NAME, {
    status: 'ready',
    vcpu: 1,
    memoryBytes: 4 * GIB,
    image: SNAPSHOT_IMAGE,
    onCreate: () => markersB.write(before)
  });
  browsed.api.onReboot.set('bb-snap-browser', () => markersB.write(after));
  const entry = `${JSON.stringify({ command: 'node', args: [SCRIPT, `http://127.0.0.1:${page.address().port}/`], env: {} })}\n`;
  const ran = await browsed.bridge(
    ['bb-snap-browser', 'browser', '--cdp-port', cdpPort, '--spawn-socket', browsed.api.spawnSocketOf('bb-snap-browser'),
      ...markersB.flags, '--snapshot-poll-ms', '20', '--snapshot-reboot-ms', '5000', '--snapshot-budget-ms', '8000'],
    { input: entry }
  );
  assert.equal(ran.code, 0, ran.stderr);
  assert.ok(ran.stdout.includes('Snapshot Screen Ready'), ran.stdout);
  assert.ok(browsed.api.log.includes('createVmFromSnapshot bb-snap-browser'), browsed.api.log.join(', '));
  assert.ok(!browsed.api.log.includes('createVm bb-snap-browser'), browsed.api.log.join(', '));
});

test('missing, unready, wrong-size, or imageRef-mismatched snapshots log one plain line and fall back to image create', async t => {
  for (const [label, snapConfig] of [
    ['missing', null],
    ['pending', { status: 'pending', vcpu: 1, memoryBytes: 4 * GIB, image: SNAPSHOT_IMAGE }],
    ['wrong-vcpu', { status: 'ready', vcpu: 2, memoryBytes: 4 * GIB, image: SNAPSHOT_IMAGE }],
    ['wrong-mem', { status: 'ready', vcpu: 1, memoryBytes: 8 * GIB, image: SNAPSHOT_IMAGE }]
  ]) {
    const { api, bridge } = await standIn(t, { image: SNAPSHOT_IMAGE });
    if (snapConfig) api.snapshots.set(SNAPSHOT_NAME, snapConfig);
    const name = `bb-snap-${label}`;
    const woke = await bridge([name, 'wake']);
    assert.equal(woke.code, 0, `${label}: ${woke.stderr}`);
    assert.deepEqual(woke.lines, ['woke', SNAPSHOT_IMAGE], label);
    assert.equal(woke.stderr.trim().split('\n').length, 1, `${label}: one plain log line: ${woke.stderr}`);
    assert.match(woke.stderr, new RegExp(`^boxd-bridge: snapshot ${SNAPSHOT_NAME} `), label);
    assert.ok(api.log.includes(`getSnapshot ${SNAPSHOT_NAME}`), `${label}: ${api.log.join(', ')}`);
    assert.ok(!api.log.includes(`createVmFromSnapshot ${name}`), `${label}: ${api.log.join(', ')}`);
    assert.ok(!api.log.includes(`destroyVm ${name}`), `${label}: ${api.log.join(', ')}`);
    assert.ok(api.log.includes(`createVm ${name}`), `${label}: ${api.log.join(', ')}`);
  }

  // imageRef mismatch after createFromSnapshot: deletes copy, waits until getVm says it is gone, logs one line, falls back.
  const { api, bridge } = await standIn(t, { image: SNAPSHOT_IMAGE });
  api.snapshots.set(SNAPSHOT_NAME, {
    status: 'ready',
    vcpu: 1,
    memoryBytes: 4 * GIB,
    image: 'registry.example/acme/agent@sha256:' + '0'.repeat(64)
  });
  api.destroyLinger.set('bb-snap-img', 2);
  const woke = await bridge(['bb-snap-img', 'wake', '--snapshot-poll-ms', '15']);
  assert.equal(woke.code, 0, woke.stderr);
  assert.deepEqual(woke.lines, ['woke', SNAPSHOT_IMAGE]);
  assert.equal(woke.stderr.trim().split('\n').length, 1, woke.stderr);
  assert.match(woke.stderr, /imageRef/);
  const idxSnapCreate = api.log.indexOf('createVmFromSnapshot bb-snap-img');
  const idxDestroy = api.log.indexOf('destroyVm bb-snap-img');
  const idxFallback = api.log.indexOf('createVm bb-snap-img');
  assert.ok(idxSnapCreate >= 0 && idxSnapCreate < idxDestroy && idxDestroy < idxFallback, api.log.join(', '));
  assert.ok(api.log.slice(idxDestroy + 1, idxFallback).filter(call => call === 'getVm bb-snap-img').length >= 3,
    `waited until getVm confirmed gone: ${api.log.join(', ')}`);
});

test('unchanged or missing markers after reboot delete the copy, wait until gone, log without hashes, and fall back', async t => {
  const before = { bootId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', desk: 'a'.repeat(64), cdp: 'b'.repeat(64) };
  for (const [label, after] of [
    ['cdp-unchanged', { bootId: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', desk: 'c'.repeat(64), cdp: before.cdp }],
    ['boot-unchanged', { bootId: before.bootId, desk: 'd'.repeat(64), cdp: 'e'.repeat(64) }],
    ['desk-missing', { bootId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc', desk: null, cdp: 'f'.repeat(64) }]
  ]) {
    const { api, bridge } = await standIn(t, { image: SNAPSHOT_IMAGE });
    const markers = await markerFixture();
    const name = `bb-rot-${label}`;
    api.snapshots.set(SNAPSHOT_NAME, {
      status: 'ready',
      vcpu: 1,
      memoryBytes: 4 * GIB,
      image: SNAPSHOT_IMAGE,
      onCreate: () => markers.write(before)
    });
    api.onReboot.set(name, () => markers.write(after));
    api.destroyLinger.set(name, 2);

    const woke = await bridge([name, 'wake', ...markers.flags, '--snapshot-poll-ms', '20', '--snapshot-reboot-ms', '300', '--snapshot-budget-ms', '5000']);
    assert.equal(woke.code, 0, `${label}: ${woke.stderr}`);
    assert.deepEqual(woke.lines, ['woke', SNAPSHOT_IMAGE], label);
    assert.equal(woke.stderr.trim().split('\n').length, 1, `${label}: ${woke.stderr}`);
    assertNoMarkerLeaks(woke, [...Object.values(before), ...Object.values(after)]);
    const idxReboot = api.log.indexOf(`rebootVm ${name}`);
    const idxDestroy = api.log.indexOf(`destroyVm ${name}`);
    const idxFallback = api.log.indexOf(`createVm ${name}`);
    assert.ok(idxReboot >= 0 && idxReboot < idxDestroy && idxDestroy < idxFallback, `${label}: ${api.log.join(', ')}`);
  }
});

test('a reboot that never finishes past the overall snapshot budget deletes the copy, waits until gone, and falls back', async t => {
  const { api, bridge } = await standIn(t, { image: SNAPSHOT_IMAGE });
  const markers = await markerFixture();
  const before = { bootId: 'dddddddd-dddd-4ddd-8ddd-dddddddddddd', desk: '5'.repeat(64), cdp: '6'.repeat(64) };
  api.snapshots.set(SNAPSHOT_NAME, {
    status: 'ready',
    vcpu: 1,
    memoryBytes: 4 * GIB,
    image: SNAPSHOT_IMAGE,
    onCreate: () => markers.write(before)
  });
  api.onReboot.set('bb-snap-budget', machine => {
    machine.status = 'pending';
    machine.pendingPolls = Infinity;
  });
  api.destroyLinger.set('bb-snap-budget', 1);

  const woke = await bridge(['bb-snap-budget', 'wake', ...markers.flags, '--snapshot-poll-ms', '20', '--snapshot-reboot-ms', '5000', '--snapshot-budget-ms', '1500']);
  assert.equal(woke.code, 0, woke.stderr);
  assert.deepEqual(woke.lines, ['woke', SNAPSHOT_IMAGE]);
  assert.equal(woke.stderr.trim().split('\n').length, 1, woke.stderr);
  assertNoMarkerLeaks(woke, Object.values(before));
  const idxReboot = api.log.indexOf('rebootVm bb-snap-budget');
  const idxDestroy = api.log.indexOf('destroyVm bb-snap-budget');
  const idxFallback = api.log.indexOf('createVm bb-snap-budget');
  assert.ok(idxReboot >= 0 && idxReboot < idxDestroy && idxDestroy < idxFallback, api.log.join(', '));
});

test('if deleting a failed snapshot copy fails or the machine never disappears, boxd-bridge stops with an error and never falls back', async t => {
  const before = { bootId: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee', desk: '7'.repeat(64), cdp: '8'.repeat(64) };

  // Delete RPC fails.
  const refused = await standIn(t, { image: SNAPSHOT_IMAGE });
  const markersA = await markerFixture();
  refused.api.snapshots.set(SNAPSHOT_NAME, {
    status: 'ready',
    vcpu: 1,
    memoryBytes: 4 * GIB,
    image: SNAPSHOT_IMAGE,
    onCreate: () => markersA.write(before)
  });
  refused.api.destroyRefused.add('bb-snap-del-fail');
  const failA = await refused.bridge(['bb-snap-del-fail', 'wake', ...markersA.flags, '--snapshot-poll-ms', '20', '--snapshot-reboot-ms', '250', '--snapshot-budget-ms', '5000']);
  assert.equal(failA.code, 1);
  assert.equal(failA.stdout, '', 'never hands out a computer');
  assert.match(failA.stderr, /deleting bb-snap-del-fail failed/);
  assertNoMarkerLeaks(failA, Object.values(before));
  assert.ok(!refused.api.log.includes('createVm bb-snap-del-fail'), `never falls back: ${refused.api.log.join(', ')}`);
  assert.ok(!refused.api.log.includes('setProxyAuth bb-snap-del-fail'), refused.api.log.join(', '));

  // Delete RPC succeeds, but getVm keeps reporting the machine past the delete wait.
  const stuck = await standIn(t, { image: SNAPSHOT_IMAGE });
  const markersB = await markerFixture();
  stuck.api.snapshots.set(SNAPSHOT_NAME, {
    status: 'ready',
    vcpu: 1,
    memoryBytes: 4 * GIB,
    image: SNAPSHOT_IMAGE,
    onCreate: () => markersB.write(before)
  });
  stuck.api.destroyLinger.set('bb-snap-del-stuck', Infinity);
  const failB = await stuck.bridge(['bb-snap-del-stuck', 'wake', ...markersB.flags, '--snapshot-poll-ms', '20', '--snapshot-reboot-ms', '250', '--snapshot-budget-ms', '5000', '--snapshot-delete-ms', '150']);
  assert.equal(failB.code, 1);
  assert.equal(failB.stdout, '', 'never hands out a computer');
  assert.match(failB.stderr, /still present after delete/);
  assertNoMarkerLeaks(failB, Object.values(before));
  assert.ok(!stuck.api.log.includes('createVm bb-snap-del-stuck'), `never falls back: ${stuck.api.log.join(', ')}`);
  assert.ok(!stuck.api.log.includes('setProxyAuth bb-snap-del-stuck'), stuck.api.log.join(', '));
});

test('existing computers, custom-sized computers, and non-digest images never call snapshots.get', async t => {
  const { api, bridge } = await standIn(t, { image: SNAPSHOT_IMAGE });
  api.snapshots.set(SNAPSHOT_NAME, { status: 'ready', vcpu: 1, memoryBytes: 4 * GIB, image: SNAPSHOT_IMAGE });

  // Existing computer.
  await api.seed('bb-snap-existing', { status: 'hibernated', bootTimeMs: 1500 });
  const wokeExisting = await bridge(['bb-snap-existing', 'wake']);
  assert.equal(wokeExisting.code, 0, wokeExisting.stderr);

  // Custom-sized computer (even if 1 vCPU / 4 GiB is requested via --size).
  const wokeSized = await bridge(['bb-snap-sized', 'wake', '--size', '2,8192,16384']);
  assert.equal(wokeSized.code, 0, wokeSized.stderr);
  const wokeSizedOne = await bridge(['bb-snap-sized-1', 'wake', '--size', '1,4096,10240']);
  assert.equal(wokeSizedOne.code, 0, wokeSizedOne.stderr);

  // Image without sha256 digest.
  const wokeTag = await bridge(['bb-snap-nodigest', 'wake'], { extra: { SPRITES_IMAGE: 'registry.example/acme/agent:latest' } });
  assert.equal(wokeTag.code, 0, wokeTag.stderr);

  assert.ok(!api.log.some(call => call.startsWith('getSnapshot')), `zero snapshots.get calls: ${api.log.join(', ')}`);
  assert.ok(!api.log.some(call => call.startsWith('createVmFromSnapshot')), `zero createVmFromSnapshot calls: ${api.log.join(', ')}`);
});
