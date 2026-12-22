import assert from 'node:assert/strict';
import test from 'node:test';
import { readFile, writeFile, mkdir, readdir, symlink } from 'node:fs/promises';
import { readdirSync, readFileSync } from 'node:fs';
import { createServer as createHttpServer } from 'node:http';
import { connect, createServer as createTcpServer } from 'node:net';
import { join, dirname } from 'node:path';
import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { localDaemon } from '@earendil-works/pi-env';
import { boxdStandIn } from './boxd-stand-in.mjs';
import { computerBridge, validComputer, offeredComputers, spritesComputers, spriteName, wakeSprite, screenScript, deskAction, parseSize, tuneSpritesBridges } from '../computers.mjs';
import { fillSignIn } from '../sign-in.mjs';
import { desktop } from '../desktop.mjs';
import { failureReason } from '../runtime.mjs';
import { getCurrentTools } from '@earendil-works/pi-ai/utils/transcript';
import { logOnFailure, spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';
import { setTimeout as pause } from 'node:timers/promises';
import { createRuntime, ownToolNames, TOOL_LIMIT } from '../runtime.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';

const BRIDGE = join(dirname(fileURLToPath(import.meta.url)), '..', 'sprites-bridge.mjs');
// A 300 ms boot limit (tuneSpritesBridges, the bridge's --boot-ms) stands for
// a Sprite whose relay never answers. The bridge gives each platform request
// the same limit, which a loaded host can miss, so these tests time only the
// wait for the relay: in the bridge they start, a request's timeout never fires.
const RELAY_BOOT_LIMIT = {
  NODE_OPTIONS: `--import=data:text/javascript,${encodeURIComponent('AbortSignal.timeout = () => new AbortController().signal;')}`
};
const shortBoot = t => { const untune = tuneSpritesBridges({ bootMs: 300 }); t.after(untune); return untune; };

test('a computer is none, local, or a named sprite; anything else is refused', () => {
  assert.equal(validComputer(null), null);
  assert.equal(validComputer(undefined), null);
  assert.deepEqual(validComputer({ provider: 'local' }), { provider: 'local' });
  assert.deepEqual(validComputer({ provider: 'sprites', name: 'ss-bot-1' }), { provider: 'sprites', name: 'ss-bot-1' });
  // Whether the notes file is read: a boolean, or not said (not read).
  assert.deepEqual(validComputer({ provider: 'local', notesFile: true }), { provider: 'local', notesFile: true });
  assert.deepEqual(validComputer({ provider: 'sprites', name: 'ss-bot-1', notesFile: false }), { provider: 'sprites', name: 'ss-bot-1', notesFile: false });
  for (const bad of [{ provider: 'local', name: 'x' }, { provider: 'sprites' }, { provider: 'sprites', name: 'Bad Name' },
    { provider: 'sprites', name: '../x' }, { provider: 'docker' }, [], 'local', true, { provider: 'local', notesFile: 'yes' },
    { provider: 'local', notesFile: 1 }, { provider: 'sprites', name: 'ss-bot-1', notesFile: null }]) assert.equal(validComputer(bad), undefined, JSON.stringify(bad));
  // A folder on a machine over SSH: a host, a Unix user and an absolute folder, nothing else.
  const ssh = { provider: 'ssh', host: 'homeserver', user: 'jordan', folder: '/home/jordan/work', keyring: 'person-1' };
  assert.deepEqual(validComputer({ ...ssh, notesFile: true }), { ...ssh, notesFile: true });
  assert.deepEqual(validComputer({ ...ssh, keyring: 'agent-7' }), { ...ssh, keyring: 'agent-7' }, "an agent's own keyring");
  // Either kind of SSH computer may keep its Sprite for the screen; a held one may not.
  assert.deepEqual(validComputer({ ...ssh, retainedBrowser: true }), { ...ssh, retainedBrowser: true }, 'a screen beside SSH');
  for (const port of [1, 22, 2222, 65535]) {
    const explicit = { ...ssh, port, retainedBrowser: true };
    assert.deepEqual(validComputer(explicit), explicit);
  }
  const configured = { ...ssh, keyring: 'configured-review', folder: '/srv/work/agent' };
  assert.deepEqual(validComputer({ ...configured, retainedBrowser: true }), { ...configured, retainedBrowser: true });
  for (const bad of [{ ...ssh, retainedBrowser: false }, { ...ssh, retainedBrowser: 'yes' }, { ...ssh, retainedBrowser: true, held: true }])
    assert.equal(validComputer(bad), undefined, JSON.stringify(bad));
  for (const bad of [{ ...ssh, folder: 'work' }, { ...ssh, folder: '/home/jordan/../root' }, { ...ssh, user: 'Root Admin' },
    { ...ssh, host: '-oProxyCommand=x' }, { ...ssh, host: 'a b' }, { ...configured, port: 2222 }, { ...ssh, folder: '/x\nrm -rf /' },
    { provider: 'ssh', host: 'homeserver', user: 'jordan' }, { ...ssh, keyring: undefined }, { ...ssh, keyring: '../x' }]) assert.equal(validComputer(bad), undefined, JSON.stringify(bad));
  for (const port of [0, 65536, -1, null, false, '22', 22.5]) assert.equal(validComputer({ ...ssh, port }), undefined);
  // A Sprite's size, when Rails sets one other than the install's default: whole CPUs, MiB of memory and of disk.
  const size = { cpus: 4, memoryMib: 8192, diskMib: 16384 };
  assert.deepEqual(validComputer({ provider: 'sprites', name: 'ss-bot-1', size }), { provider: 'sprites', name: 'ss-bot-1', size });
  for (const bad of [{ ...size, cpus: 0 }, { ...size, memoryMib: 1.5 }, { ...size, diskMib: '8192' }, { cpus: 4, memoryMib: 8192 },
    { ...size, gpus: 1 }, null, [4, 8192, 16384], { ...size, memoryMib: 2 ** 40 }])
    assert.equal(validComputer({ provider: 'sprites', name: 'ss-bot-1', size: bad }), undefined, JSON.stringify(bad));
  assert.equal(validComputer({ provider: 'local', size }), undefined, 'only a Sprite has a size');
  assert.deepEqual(parseSize('4,8192,16384'), size);
  for (const bad of ['4,8192', '0,8192,16384', '4,8192,16384,1', 'a,b,c', '']) assert.equal(parseSize(bad), undefined, bad);
});

// A sidecar that can't reach the platform's private network (a firewall
// between, or another host's) reaches each Sprite's relay through the
// platform's own connection instead: SPRITES_RELAY=connect.
test('with SPRITES_RELAY=connect a Sprite is reached through the platform, never at its private address', async t => {
  const root = await privateDir('omakase-sprites-connect-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image, SPRITES_RELAY: 'connect' });
  const computers = spritesComputers({ token: api.token, image: api.image, onLog: logOnFailure(t) });
  t.after(async () => { computers.close(); await api.close(); });

  const env = await computers.env('ss-b7-c13');
  let output = '';
  const ran = await env.exec('pwd', { onOutput: text => { output += text; } }, ctx);
  assert.equal(ran.ok, true);
  assert.equal(output.trim(), api.homeOf('ss-b7-c13'));
  assert.ok(api.log.includes('GET /v2/sprites/ss-b7-c13/connect'), api.log.join('\n'));
  assert.equal(api.direct(), 0, 'connected to the private address');
});

// The size Rails sends is what a new Sprite is made with; one already made keeps its own.
test('a sprite computer with a size is made with it, and a start keeps the size it was made with', async t => {
  const root = await privateDir('omakase-sprites-size-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const computers = spritesComputers({ idleMs: 400, token: api.token, image: api.image, onLog: logOnFailure(t) });
  t.after(async () => { computers.close(); await api.close(); });

  await computers.env('ss-b9-c1', { cpus: 4, memoryMib: 8192, diskMib: 16384 });
  const { vcpu, mem_mib, disk_mib } = api.sprites.get('ss-b9-c1').created;
  assert.deepEqual({ vcpu, mem_mib, disk_mib }, { vcpu: 4, mem_mib: 8192, disk_mib: 16384 });

  await wakeSprite('ss-b9-c2');
  const plain = api.sprites.get('ss-b9-c2').created;
  assert.deepEqual([plain.vcpu, plain.mem_mib, plain.disk_mib], [2, 2048, 8192], 'without a size, today\'s');

  await api.stop('ss-b9-c2');
  await wakeSprite('ss-b9-c2', { cpus: 1, memoryMib: 1024, diskMib: 8192 });
  assert.equal(api.log.filter(line => line === 'POST /v1/sprites').length, 2, 'started, not made again');
  assert.equal(api.sprites.get('ss-b9-c2').mem_mib, 2048);
});

// A self-serve agent's (Computer#self_serve?) sleeps after 15 minutes idle, so it frees
// its place under the platform's awake cap; every other Sprite never sleeps for idleness.
test('a self-serve sprite, said with idleStop, is made to sleep when idle; any other never is', async t => {
  assert.deepEqual(validComputer({ provider: 'sprites', name: 'ss-bot-1', idleStop: true }), { provider: 'sprites', name: 'ss-bot-1', idleStop: true });
  for (const bad of [{ provider: 'sprites', name: 'ss-bot-1', idleStop: false }, { provider: 'local', idleStop: true }])
    assert.equal(validComputer(bad), undefined, JSON.stringify(bad));
  const root = await privateDir('omakase-sprites-idle-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const computers = spritesComputers({ idleMs: 400, token: api.token, image: api.image, onLog: logOnFailure(t) });
  t.after(async () => { computers.close(); await api.close(); });

  await computers.env('ss-b9-c3', undefined, { idleStop: true });
  assert.equal(api.sprites.get('ss-b9-c3').created.idle_stop_after, '15m');
  await wakeSprite('ss-b9-c4', { cpus: 1, memoryMib: 1024, diskMib: 8192 }, { idleStop: true });
  assert.equal(api.sprites.get('ss-b9-c4').created.idle_stop_after, '15m');
  await wakeSprite('ss-b9-c5');
  assert.equal(api.sprites.get('ss-b9-c5').created.idle_stop_after, '0');
  await assert.rejects(wakeSprite('ss-b9-c6', undefined, { existing: true, idleStop: true }));
  assert.equal(api.sprites.has('ss-b9-c6'), false, 'a wake by name never makes one');
});

test('the sidecar offers local only in trusted mode, and sprites only with a token and an image', () => {
  assert.deepEqual({ ...offeredComputers({ execution: 'none' }) }, { local: false, sprites: false, boxd: false, ssh: false });
  assert.deepEqual({ ...offeredComputers({ execution: 'trusted-local-single-tenant' }) }, { local: true, sprites: false, boxd: false, ssh: false });
  assert.deepEqual({ ...offeredComputers({ execution: 'none', sprites: { token: '', image: 'i' } }) }, { local: false, sprites: false, boxd: false, ssh: false });
  assert.deepEqual({ ...offeredComputers({ execution: 'none', sprites: { token: 't' } }) }, { local: false, sprites: false, boxd: false, ssh: false });
  assert.deepEqual({ ...offeredComputers({ execution: 'none', sprites: { token: 't', image: 'i' } }) }, { local: false, sprites: true, boxd: false, ssh: false });
  assert.deepEqual({ ...offeredComputers({ execution: 'none', ssh: { dir: '/rails/storage/agent/ssh' } }) }, { local: false, sprites: false, boxd: false, ssh: true });
  assert.throws(() => spritesComputers({}), /sprites_token_required/);
  assert.throws(() => spritesComputers({ token: 't' }), /sprites_image_required/);
});

// Points the bridge (a child process) at the stand-in for one test.
function spritesEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

// A boxd machine's daemon is an exec stream boxd sees as a connection to it, and pi-env pings
// down it every five seconds, so while it is open the machine is never idle and never sleeps
// As a Sprite's, the bridge closes it once no
// request has been in flight for its idle time; work running longer keeps it.
test('a boxd computer\'s daemon stream closes when idle, and stays open while work runs past its idle time', async t => {
  const api = await boxdStandIn({ machineEnv: await (async () => {
    const dir = await privateDir('omakase-boxd-daemon-');
    await symlink(localDaemon(), join(dir, 'pi-env'));
    return { PATH: `${dir}:${dirname(process.execPath)}:/usr/bin:/bin` };
  })() });
  spritesEnv(t, { BOXD_BASE_URL: api.url, BOXD_API_KEY: api.token, SPRITES_IMAGE: api.image });
  const computers = spritesComputers({ idleMs: 200, token: api.token, image: api.image, bridge: computerBridge('boxd'), onLog: logOnFailure(t) });
  t.after(async () => { computers.close(); await api.close(); });

  const env = await computers.env('ss-b11-c1');
  let output = '';
  // A second, five times its idle time, with a request in flight throughout.
  const ran = await env.exec('sleep 1; printf done', { onOutput: text => { output += text; } }, ctx);
  assert.equal(ran.ok, true, JSON.stringify(ran));
  assert.deepEqual([ran.value.exitCode, output], [0, 'done']);

  await waitFor(() => api.streams() === 0, 5000, 'the daemon stream stayed open when idle, keeping the machine awake', 25);
  // And its bridge is gone, so the next request starts a new one (as the Sprite's test below).
  await waitFor(async () => (await bridgesRunning()).length === 0, 5000, 'the idle bridge did not exit', 25);
  const again = await env.exec('printf again', { onOutput: () => {} }, ctx);
  assert.equal(again.ok, true, 'the next request opens it again');
});

// The sidecar, not the bridge, says when a daemon connection is idle, and lets it go before the
// bridge is stopped, so the next request starts a new bridge. When the bridge decided, a request
// sent as it went went to it and was lost, however slowly its exit was seen.
test('a request after a computer\'s idle time reaches a new bridge, never one on its way out', async t => {
  const api = await boxdStandIn({ machineEnv: await (async () => {
    const dir = await privateDir('omakase-boxd-linger-');
    await symlink(localDaemon(), join(dir, 'pi-env'));
    return { PATH: `${dir}:${dirname(process.execPath)}:/usr/bin:/bin` };
  })() });
  spritesEnv(t, { BOXD_BASE_URL: api.url, BOXD_API_KEY: api.token, SPRITES_IMAGE: api.image });
  // The real bridge, under one that is slow to go once it has stopped: as a loaded host is to reap it.
  const dir = await privateDir('omakase-boxd-lingering-bridge-');
  const bridge = join(dir, 'boxd-bridge.mjs');
  await writeFile(bridge, `import { spawn } from 'node:child_process';
const child = spawn(process.execPath, [${JSON.stringify(computerBridge('boxd'))}, ...process.argv.slice(2)], { stdio: 'inherit' });
process.on('SIGTERM', () => child.kill('SIGTERM'));
child.on('exit', code => setTimeout(() => process.exit(code ?? 1), process.argv.includes('serve') ? 1000 : 0));
`);
  const computers = spritesComputers({ idleMs: 200, token: api.token, image: api.image, bridge, onLog: logOnFailure(t) });
  t.after(async () => { computers.close(); await api.close(); });

  const env = await computers.env('ss-b11-c2');
  assert.equal((await env.exec('printf one', { onOutput: () => {} }, ctx)).ok, true);
  await waitFor(() => api.streams() === 0, 5000, 'the daemon stream stayed open when idle', 25);
  let output = '';
  const again = await env.exec('printf again', { onOutput: text => { output += text; } }, ctx);
  assert.equal(again.ok, true, JSON.stringify(again));
  assert.equal(output, 'again');
});

// The computer bridges this process runs, by their command lines.
async function bridgesRunning() {
  const found = [];
  for (const pid of await children()) {
    const line = await readFile(`/proc/${pid}/cmdline`, 'utf8').catch(error => { if (PROC_GONE.has(error.code)) return ''; throw error; });
    if (line.includes('-bridge.mjs')) found.push(pid);
  }
  return found;
}

// This process's children, zombies included: a child stays one until Node
// reaps it, and Node runs its exit handlers as it reaps it.
const PROC_GONE = new Set(['ENOENT', 'ESRCH', 'EACCES']);
async function children() {
  const found = [];
  for (const pid of await readdir('/proc')) {
    if (!/^\d+$/.test(pid)) continue;
    const stat = await readFile(`/proc/${pid}/stat`, 'utf8').catch(error => { if (PROC_GONE.has(error.code)) return ''; throw error; });
    if (Number(stat.slice(stat.lastIndexOf(')') + 2).split(' ')[1]) === process.pid) found.push(Number(pid));
  }
  return found;
}

// The real bridge, the real relay and pi-env daemon, and pi-env's
// RemoteExecutionEnv, against a loopback stand-in of the Sprites API.
test('a sprite computer: created once with the image, relay secret and settings; files and shell in its home folder; idle disconnect; a stopped sprite is started again', async t => {
  const root = await privateDir('omakase-sprites-');
  // The spawner holds these by mistake: what it starts gets a fixed environment, so never them.
  const api = await spritesStandIn(root, { spawnerEnv: { SPRITE_RELAY_SECRET: 'f'.repeat(64), PI_DESKTOP_TOKEN: 'e'.repeat(64) } });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const computers = spritesComputers({ idleMs: 400, token: api.token, image: api.image, onLog: logOnFailure(t) });
  t.after(async () => { computers.close(); await api.close(); });

  const env = await computers.env('ss-b7-c12');
  const home = api.homeOf('ss-b7-c12');
  assert.equal(env.cwd, home);
  assert.equal((await env.writeFile('hello.txt', 'from the agent\n', ctx)).ok, true);
  assert.equal(await readFile(join(home, 'hello.txt'), 'utf8'), 'from the agent\n');
  let output = '';
  const ran = await env.exec('printf "%s:%s|" "$(pwd)" "$(cat hello.txt)"; printf "%s%s%s" "${SPRITES_TOKEN-unset}" "${SPRITE_RELAY_SECRET-}" "${PI_DESKTOP_TOKEN-}" >&2', { onOutput: text => { output += text; } }, ctx);
  assert.equal(ran.ok, true);
  assert.equal(ran.value.exitCode, 0);
  // The Sprite's shell runs in its home folder and sees none of the sidecar's
  // environment, nor the relay's secret, nor the desktop's bearer.
  // stdout and stderr are separate streams, so either may arrive first.
  assert.equal(output.replace('unset', ''), `${home}:from the agent|`);
  assert.ok(output.startsWith('unset') || output.endsWith('unset'), output);

  // The create settings cannot be changed later, so they are pinned here.
  // Never stopped for idleness ('0' is never to sprited's ParseIdle), so a
  // woken desktop's browser is not cold-booted into a blank first screenshot.
  const created = api.sprites.get('ss-b7-c12').created;
  const { env: guest, ...settings } = created;
  assert.deepEqual(settings, { name: 'ss-b7-c12', image: api.image, port: 8080, vcpu: 2, mem_mib: 2048, disk_mib: 8192,
    idle_stop_after: '0', idle_destroy_after: '0' });
  assert.deepEqual(Object.keys(guest).sort(), ['PORT', 'SPRITE_RELAY_SECRET']);
  assert.match(guest.SPRITE_RELAY_SECRET, /^[0-9a-f]{64}$/);
  assert.ok(!JSON.stringify(created).includes(api.token), 'the token never reaches the sprite');
  assert.equal(api.log.filter(line => line === 'POST /v1/sprites').length, 1);

  // Idle: the bridge disconnects, so nothing of ours keeps the Sprite awake.
  await waitFor(() => api.connections() === 0, 5000, 'bridge did not disconnect when idle', 25);
  // The socket closes just before the bridge exits. Wait until Node has reaped
  // it, which is when pi-env sees the exit: a fixed wait let a loaded host's
  // next request go to the dying bridge and fail as a lost connection.
  const { relay, spawner } = api.sprites.get('ss-b7-c12');
  await waitFor(async () => (await children()).every(pid => pid === relay.pid || pid === spawner.pid), 5000, 'bridge process did not exit', 25);
  // The platform stops it later; the next request starts it again, files kept.
  await api.stop('ss-b7-c12');
  const again = await computers.env('ss-b7-c12');
  assert.equal((await again.readTextFile(`${home}/hello.txt`, ctx)).value, 'from the agent\n');
  assert.equal(api.log.filter(line => line === 'POST /v1/sprites').length, 1, 'created once');
  assert.equal(api.log.filter(line => line === 'POST /v1/sprites/ss-b7-c12/start').length, 1, 'started again');
});

test('a sprite name is the agent\'s prefix and the conversation id, within the platform\'s limit', () => {
  assert.equal(spriteName('acme-staging-b1', 42), 'acme-staging-b1-c42');
  assert.throws(() => spriteName('x'.repeat(60), 42), /invalid_sprite_name/);
});

test('the relay closes a connection without the secret before any daemon starts', async t => {
  const root = await privateDir('omakase-sprites-relay-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const computers = spritesComputers({ idleMs: 400, token: api.token, image: api.image, onLog: logOnFailure(t) });
  t.after(async () => { computers.close(); await api.close(); });
  await computers.env('ss-b9-c1');
  const { port } = api.sprites.get('ss-b9-c1');
  const answer = await new Promise(resolve => {
    const socket = connect(port, '127.0.0.1', () => socket.write(`AGENT-RELAY ${'0'.repeat(64)} ${'a'.repeat(32)}\n`));
    let got = '';
    socket.on('data', data => { got += data; });
    socket.on('close', () => resolve(got));
    socket.on('error', () => {});
  });
  assert.equal(answer, '', 'no daemon sync line without the secret');
});

test('a sprite computer is refused without a valid token, or with an image the platform has not approved', async t => {
  const root = await privateDir('omakase-sprites-denied-');
  const api = await spritesStandIn(root);
  for (const [token, image] of [['wrong-token', api.image], [api.token, 'registry.example/acme/other:1']]) {
    spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: token, SPRITES_IMAGE: image });
    const computers = spritesComputers({ token, image, onLog: logOnFailure(t) });
    await assert.rejects(computers.env('ss-b8-c1'));
    computers.close();
  }
  await api.close();
  assert.equal(api.sprites.size, 0);
});

test('an agent whose definition names a sprite runs its shell on its own Sprite, in its home folder, and nowhere on this machine', async t => {
  const root = await privateDir('omakase-sprites-runtime-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-sprites-bot-');
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image } }, {
    ...scriptedProvider([message(call('bash', { command: 'pwd > where.txt' }), { stopReason: 'toolUse' }), message('done')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: rails.invoke, onComputerLog: () => {} });
  t.after(async () => { await runtime.close(); await api.close(); });
  assert.deepEqual({ ...runtime.offered }, { local: false, sprites: true, boxd: false, ssh: false });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sub = await runtime.submit(id, { ...scope, requestId: 'shell', content: 'where are you?',
    definition: definition({ computer: { provider: 'sprites', name: 'ss-b3' } }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  const home = api.homeOf(`ss-b3-c${id}`);
  assert.equal(await readFile(join(home, 'where.txt'), 'utf8'), `${home}\n`);
  await assert.rejects(readFile(join(cwd, String(id), 'where.txt')));

  // A local computer is not offered here.
  await assert.rejects(runtime.submit(id, { ...scope, requestId: 'local', content: 'x', definition: definition({ computer: { provider: 'local' } }) }), /computer_unavailable/);
});

test('a Sprite\'s notes file is read on the Sprite, from its home folder', async t => {
  const root = await privateDir('omakase-sprites-notes-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-sprites-notes-bot-');
  // A file of the same name on this machine is not the agent's.
  await writeFile(join(cwd, 'AGENTS.md'), 'From this machine.\n');
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image } }, {
    ...scriptedProvider([message('hello')]), authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {} });
  t.after(async () => { await runtime.close(); await api.close(); });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  await mkdir(api.homeOf(`ss-b4-c${id}`), { recursive: true });
  await writeFile(join(api.homeOf(`ss-b4-c${id}`), 'AGENTS.md'), 'From the Sprite.\n');
  const sub = await runtime.submit(id, { ...scope, requestId: 'hello', content: 'hello',
    definition: definition({ computer: { provider: 'sprites', name: 'ss-b4', notesFile: true } }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  const system = JSON.stringify((await (await runtime.harness.conversation(id, ctx)).context(ctx)).messages.filter(m => m.role === 'system'));
  assert.match(system, /# Notes file \(AGENTS\.md\)\\n\\nFrom the Sprite\./);
  assert.doesNotMatch(system, /From this machine/);
  assert.deepEqual((await runtime.snapshot(id, scope)).notesFile, { bytes: 17 });
});

test('at the awake cap the run stops as computers_busy, and nothing else is put to sleep', async t => {
  const root = await privateDir('omakase-sprites-busy-');
  const api = await spritesStandIn(root, { awake: 1 });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-sprites-busy-bot-');
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image }, limits: { maxRetries: 0 } }, {
    ...scriptedProvider([message('one'), message('never')]), authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {} });
  t.after(async () => { await runtime.close(); await api.close(); });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const say = async (requestId) => {
    const { id } = await runtime.create({ ...scope, requestId });
    const sub = await runtime.submit(id, { ...scope, requestId, content: 'hi', definition: definition({ computer: { provider: 'sprites', name: 'ss-b5' } }) });
    await (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
    return { id, snapshot: await runtime.snapshot(id, scope) };
  };
  const first = await say('first');
  assert.equal(first.snapshot.status, 'done');
  const second = await say('second');
  assert.deepEqual(second.snapshot.failure, { reason: 'computers_busy' });
  assert.equal(api.sprites.get(`ss-b5-c${first.id}`).state, 'running');
  assert.equal(failureReason({ reason: 'model_error', detail: 'computers_busy' }), 'computers_busy');
});

// The platform refuses to make the conversation's Sprite (a scope that allows
// only other names): the run stops saying the computer is unavailable, never
// a bare "aborted", and nothing is left behind to stop the agent's next run.
test('a computer the platform refuses to make stops the run as computer_unavailable, and the next run is not stopped by it', async t => {
  const root = await privateDir('omakase-sprites-refused-');
  const api = await spritesStandIn(root, { refuse: name => name.startsWith('ss-b7-') });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-sprites-refused-bot-');
  const logged = [];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image }, limits: { maxRetries: 0 } }, {
    ...scriptedProvider([message('answered without a computer'), message('never')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: text => logged.push(text) });
  t.after(async () => { await runtime.close(); await api.close(); });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const say = async (requestId, computer) => {
    const sub = await runtime.submit(id, { ...scope, requestId, content: 'hi', definition: definition(computer ? { computer } : {}) });
    await (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
    return runtime.snapshot(id, scope);
  };

  const refused = await say('refused', { provider: 'sprites', name: 'ss-b7' });
  assert.deepEqual(refused.failure, { reason: 'computer_unavailable' });
  assert.equal(api.sprites.has(`ss-b7-c${id}`), false);
  // The log says why, which the thread does not.
  assert.match(logged.join(''), new RegExp(`computer ss-b7-c${id} unavailable: .*403 scope_violation`));
  assert.equal(failureReason({ reason: 'model_error', detail: 'computer_unavailable' }), 'computer_unavailable');

  // Its computer turned off, the agent answers.
  const off = await say('off', null);
  assert.equal(off.status, 'done');
});

// A new person's first message makes a fresh Sprite, which may miss its boot
// limit. The same request tries it again, after a pause, and the agent answers;
// only when every try fails does the run stop as computer_unavailable.
test('a sprite that misses its boot limit is tried again and the agent answers; one that never boots stops as today', async t => {
  const root = await privateDir('omakase-sprites-slow-');
  // The computers whose Sprites don't yet say they are running.
  const slow = new Set(['ss-b8', 'ss-b6']);
  const api = await spritesStandIn(root, { unhealthy: name => slow.has(name.replace(/-c[0-9]+$/, '')) });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image, ...RELAY_BOOT_LIMIT });
  shortBoot(t);
  const cwd = await privateDir('omakase-sprites-slow-bot-');
  const logged = [];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image }, limits: { maxRetries: 0 } }, {
    ...scriptedProvider([message('answered'), message('never')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke, computerRetryMs: [50, 50],
    onComputerLog: text => {
      logged.push(text);
      // Its first boot missed the limit; by the next try it is up.
      if (/computer ss-b8-c[0-9]+ .*did not start its relay in time/.test(text)) slow.delete('ss-b8');
    } });
  t.after(async () => { await runtime.close(); await api.close(); });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const say = async name => {
    const { id } = await runtime.create({ ...scope, requestId: `create-${name}` });
    const sub = await runtime.submit(id, { ...scope, requestId: 'hello', content: 'hi', definition: definition({ computer: { provider: 'sprites', name } }) });
    await (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
    return runtime.snapshot(id, scope);
  };

  const answered = await say('ss-b8');
  assert.equal(answered.failure ?? null, null, JSON.stringify(answered.failure));
  assert.equal(answered.status, 'done');
  assert.equal(api.log.filter(line => line === 'POST /v1/sprites').length, 1, 'made once, then waited for');

  // It never boots: the tries run out and the run stops as it did before.
  logged.length = 0;
  const stopped = await say('ss-b6');
  assert.deepEqual(stopped.failure, { reason: 'computer_unavailable' });
  assert.equal(logged.join('').match(/did not start its relay in time/g)?.length, 3, 'tried three times');
});

// This process's child running `wake` for this Sprite, by its command line.
const bridgeOf = name => Number(readdirSync('/proc').find(pid => {
  if (!/^\d+$/.test(pid)) return false;
  try {
    const stat = readFileSync(`/proc/${pid}/stat`, 'utf8');
    return stat.slice(stat.lastIndexOf(')') + 2).split(' ')[1] === String(process.pid) &&
      readFileSync(`/proc/${pid}/cmdline`, 'utf8').split('\0').slice(1, 4).join(' ') === `${BRIDGE} ${name} wake`;
  } catch (error) {
    if (PROC_GONE.has(error.code)) return false;
    throw error;
  }
}));

const procState = pid => {
  try {
    const stat = readFileSync(`/proc/${pid}/stat`, 'utf8');
    return stat.slice(stat.lastIndexOf(')') + 2).split(' ')[0];
  } catch (error) {
    if (PROC_GONE.has(error.code)) return null;
    throw error;
  }
};

// A wake's bridge that stops, as a frozen process does, is stopped once it
// outlives the boot limit and its relay's checks: that wake fails, said, and
// the one waiting its turn behind it runs (#764).
test('a wake whose bridge is stuck past its boot limit fails as wake_timed_out, and the next wake then runs', async t => {
  const name = 'ss-stuck-c1';
  let frozenPid = null;
  let slow = true, lookups = 0;
  let first, next;
  // The first wake's lookup outlasts its boot limit and grace, as on a loaded
  // host, so only the bridge that wake spawned may be frozen, never the next's.
  const api = await spritesStandIn(await privateDir('omakase-sprites-stuck-'), { lookup: () => lookups++ === 0 && pause(1000), unhealthy: () => slow });
  // Time only the relay wait, as the other boot-limit tests do: a loaded host's
  // slow create or health request must not trip AbortSignal.timeout(bootMs)
  // before SIGSTOP freezes the bridge.
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image, ...RELAY_BOOT_LIMIT });
  const untune = shortBoot(t);
  t.after(async () => {
    if (frozenPid && procState(frozenPid) === 'T') {
      try { process.kill(frozenPid, 'SIGKILL'); } catch (error) { if (error.code !== 'ESRCH') throw error; }
    }
    await api.close();
    await Promise.allSettled([first, next].filter(Boolean));
  });
  const timerSpy = t.mock.method(globalThis, 'setTimeout');
  const said = [];
  first = wakeSprite(name, undefined, { onLog: line => said.push(line), graceMs: 500 });
  await waitFor(() => bridgeOf(name) > 0, 5000, `no wake bridge for ${name}`, 5);
  frozenPid = bridgeOf(name);
  process.kill(frozenPid, 'SIGSTOP');
  await waitFor(() => procState(frozenPid) === 'T', 5000, `bridge ${frozenPid} did not stop`, 5);
  next = wakeSprite(name);
  let bound;
  try {
    await assert.rejects(
      Promise.race([first, new Promise((_, reject) => {
        bound = setTimeout(() => reject(new Error('wake did not time out within short grace')), 10000);
      })]),
      { message: 'wake_timed_out' }
    );
  } finally {
    clearTimeout(bound);
  }
  assert.match(said.join(''), new RegExp(`^sprites-bridge wake ${name} stopped: still running after its boot limit and 0\\.5 s:\\n`));
  await assert.rejects(next, { message: /did not start its relay in time/ });
  assert.ok(timerSpy.mock.calls.some(call => call.arguments[1] === 300 + 60000),
    'default wakeSprite keeps the full 60 s grace beyond its boot limit');
  // With graceMs: 0 and the default boot limit, the boot limit alone still covers a normal wake.
  slow = false;
  untune();
  delete process.env.NODE_OPTIONS;
  await wakeSprite(name, undefined, { graceMs: 0 });
});

// A run its computer stopped is run again when Rails asks (Conversation::ComputerRetry),
// on the thread as it stands: the person's message, not yet answered, is
// answered, and sent nowhere twice. Only a run its computer stopped.
test('a run its computer stopped runs again on the same message when Rails asks, once its computer starts', async t => {
  const root = await privateDir('omakase-sprites-again-');
  let slow = true, bootPolls = 0;
  const api = await spritesStandIn(root, { unhealthy: () => slow || (bootPolls > 0 && bootPolls-- > 0) });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image, ...RELAY_BOOT_LIMIT });
  const untune = shortBoot(t);
  const cwd = await privateDir('omakase-sprites-again-bot-');
  const seen = [];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image }, limits: { maxRetries: 0 } }, {
    ...scriptedProvider([context => { seen.push(context.messages.filter(m => m.role === 'user').length); return message('answered'); }, message('never')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke, computerRetryMs: [], onComputerLog: logOnFailure(t) });
  t.after(async () => { await runtime.close(); await api.close(); });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sub = await runtime.submit(id, { ...scope, requestId: 'hello', content: 'hi', definition: definition({ computer: { provider: 'sprites', name: 'ss-b5' } }) });
  await (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
  assert.deepEqual((await runtime.snapshot(id, scope)).failure, { reason: 'computer_unavailable' });

  // A normal Sprite boot taking >300 ms (two health polls) after recovery must
  // not trip the 300 ms test boot limit that forced the first failure.
  slow = false;
  bootPolls = 1;
  untune();
  delete process.env.NODE_OPTIONS;
  assert.deepEqual(await runtime.continueAfterComputer(id, scope), { continued: true });
  await waitFor(async () => (await runtime.snapshot(id, scope)).status === 'done', 20000, 'continued conversation did not reach done', 25);
  assert.deepEqual(seen, [1], 'the one message, answered once');
  // Nothing stopped it now: asked again, nothing runs.
  assert.deepEqual(await runtime.continueAfterComputer(id, scope), { continued: false });
  await assert.rejects(runtime.continueAfterComputer(id, { actorId: 'mallory', workspaceId: 'one' }), error => error.status === 404);
});

// An operator holds the computer, destroys its Sprite to rebuild it, and the
// agent's next message, its notes file or a command connector must not make a
// fresh one in its place: the run stops with a plain reason, and nothing is created.
test('a held computer whose Sprite is gone is not re-created by a message, the notes file or a command connector', async t => {
  const root = await privateDir('omakase-sprites-held-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-sprites-held-bot-');
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image }, limits: { maxRetries: 0 } }, {
    ...scriptedProvider([message(call('bash', { command: 'pwd' }), { stopReason: 'toolUse' }), message('done'), message('never')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {} });
  t.after(async () => { await runtime.close(); await api.close(); });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const say = async (requestId, computer) => {
    const sub = await runtime.submit(id, { ...scope, requestId, content: 'hi', definition: definition({ computer }) });
    await (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
    return runtime.snapshot(id, scope);
  };
  assert.equal((await say('first', { provider: 'sprites', name: 'ss-b9', notesFile: true })).status, 'done');
  const name = `ss-b9-c${id}`;
  assert.equal(api.sprites.get(name).state, 'running');
  // The operator destroys it: the platform answers 404 for it from now on.
  assert.equal((await fetch(`${api.url}/v1/sprites/${name}`, { method: 'DELETE', headers: { Authorization: `Bearer ${api.token}` } })).status, 204);
  const created = () => api.log.filter(line => line === 'POST /v1/sprites').length;
  assert.equal(created(), 1);

  const held = { provider: 'sprites', name: 'ss-b9', notesFile: true, held: true };
  const answer = await say('held', held);
  assert.equal(created(), 1, 'a message re-created the Sprite');
  assert.equal(api.sprites.has(name), false);
  assert.deepEqual(answer.failure, { reason: 'computer_held' });
  await assert.rejects(runtime.connector(id, 'files', { ...scope, computer: held, entry: { command: 'mcp-files' },
    message: { jsonrpc: '2.0', id: 1, method: 'tools/list' } }), error => error.status === 503 && error.category === 'computer_held');
  assert.equal(created(), 1, 'a command connector re-created the Sprite');
  assert.equal(api.sprites.has(name), false);
  assert.equal(failureReason({ reason: 'model_error', detail: 'computer_held' }), 'computer_held');
});

// browser_upload is a screen tool, beside desktop. Like the sidecar's other
// tools it is not one of the definition's, yet the model sees it: an agent
// declaring all Rails may (Agent::TOOL_LIMIT less own-tools.json's) is
// offered exactly the limit, and Rails may not declare one by its name.
test('the desktop and browser_upload tools are the agent\'s own on a Sprite: absent on a local computer and for its helpers', async t => {
  const root = await privateDir('omakase-sprites-desktop-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-sprites-desktop-bot-');
  const seen = {};
  const toolsOf = context => getCurrentTools(context.messages).map(tool => tool.name);
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image },
    execution: 'trusted-local-single-tenant' }, {
    ...scriptedProvider([
      context => { seen.agent = toolsOf(context); return message(call('subagent', { task: 'Look.' }, { id: 'toolu_h' }), { stopReason: 'toolUse' }); },
      context => { seen.helper = toolsOf(context); return message('Looked.'); },
      message('Done.'),
      context => { seen.local = toolsOf(context); return message('Here.'); }
    ]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {} });
  t.after(async () => { await runtime.close(); await api.close(); });
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const say = async (requestId, computer) => {
    const { id } = await runtime.create({ ...scope, requestId });
    const sub = await runtime.submit(id, { ...scope, requestId, content: 'hi', definition: definition({ capabilities, computer, tools: atTheLimit }) });
    assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  };
  const capabilities = ['codemode', 'subagents', 'web_search'];
  const own = ownToolNames({ capabilities, computer: { provider: 'sprites' } });
  const atTheLimit = Array.from({ length: TOOL_LIMIT - own.length }, (_, i) => ({ name: `tool_${i}`, description: 'x', parameters: { type: 'object' } }));
  await say('sprite', { provider: 'sprites', name: 'ss-b7' });
  assert.ok(['desktop', 'browser_upload', 'visit_website'].every(name => seen.agent.includes(name)), JSON.stringify(seen.agent));
  assert.deepEqual([...seen.agent].sort(), [...atTheLimit.map(tool => tool.name), ...own].sort(), 'what Rails declared and own-tools.json says, and no more');
  assert.ok(seen.helper.includes('visit_website') && seen.helper.includes('bash'), JSON.stringify(seen.helper));
  assert.equal(seen.helper.includes('desktop') || seen.helper.includes('browser_upload'), false);
  await say('local', { provider: 'local' });
  assert.deepEqual([...seen.local].sort(), [...atTheLimit.map(tool => tool.name), ...ownToolNames({ capabilities, computer: { provider: 'local' } })].sort());
  assert.equal(seen.local.includes('desktop') || seen.local.includes('browser_upload'), false);

  const { id } = await runtime.create({ ...scope, requestId: 'named' });
  await assert.rejects(runtime.submit(id, { ...scope, requestId: 'named', content: 'hi',
    definition: definition({ tools: [{ name: 'browser_upload', description: 'x', parameters: { type: 'object' } }], computer: { provider: 'local' } }) }),
  /invalid_tools/, 'a Rails tool may not take its name');
});

// The desktop control server's part: answers POST /action with the bearer.
async function fakeDesk(token) {
  const seen = [];
  const server = createHttpServer(async (request, response) => {
    const parts = [];
    for await (const part of request) parts.push(part);
    seen.push({ method: request.method, url: request.url, authorization: request.headers.authorization, body: Buffer.concat(parts).toString('utf8') });
    if (request.headers.authorization !== `Bearer ${token}`) return void response.writeHead(401).end('{"ok":false,"error":"unauthorized"}');
    response.setHeader('content-type', 'application/json');
    response.end(JSON.stringify({ ok: true, result: 'captured', width: 1280, height: 800, image_b64: Buffer.from('\x89PNG').toString('base64') }));
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  return { seen, port: server.address().port, close: () => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); }) };
}

test('the desktop tool reaches the screen through the relay, which alone adds the bearer; nothing runs on the computer', async t => {
  const root = await privateDir('omakase-sprites-desk-');
  const bearer = 'd'.repeat(64);
  const desk = await fakeDesk(bearer);
  // The screen's browser, which a desktop action on a Sprite just made waits for.
  let devtoolsRequests = 0;
  const devtools = createHttpServer((request, response) => { devtoolsRequests++; response.writeHead(404).end(); });
  await new Promise(resolve => devtools.listen(0, '127.0.0.1', resolve));
  const devtoolsPort = devtools.address().port;
  const api = await spritesStandIn(root, { guestEnv: { PI_DESKTOP_TOKEN: bearer }, relayArgs: ['--desk-port', String(desk.port)] });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(tuneSpritesBridges({ cdpPort: String(devtoolsPort) }));
  t.after(async () => {
    if (!t.passed) {
      t.diagnostic(`desktop relay context: devtoolsPort=${devtoolsPort} devtoolsRequests=${devtoolsRequests} deskPort=${desk.port} deskSeen=${desk.seen.length} apiUrl=${api.url} apiLog=${JSON.stringify(api.log)}`);
    }
    await api.close();
    await desk.close();
    devtools.close();
  });
  const env = { id: 'sprites:ss-b4-c2', exec: async () => { throw new Error('the desktop ran a command on the computer'); } };

  const result = await desktop.execute({ action: 'click', x: 10, y: 20 }, { env }, ctx);
  assert.equal(result.output[0].text, 'captured (1280x800)');
  assert.equal(result.output[1].type, 'image');
  assert.deepEqual(desk.seen, [{ method: 'POST', url: '/action', authorization: `Bearer ${bearer}`, body: '{"action":"click","x":10,"y":20}' }]);

  // Without the relay's secret the desk is never reached.
  const { port } = api.sprites.get('ss-b4-c2');
  const answer = await new Promise(resolve => {
    const socket = connect(port, '127.0.0.1', () => socket.write(`AGENT-DESK ${'0'.repeat(64)}\n{"action":"screenshot"}\n`));
    let got = '';
    socket.on('data', data => { got += data; });
    socket.on('close', () => resolve(got));
    socket.on('error', () => {});
  });
  assert.equal(answer, '');
  assert.equal(desk.seen.length, 1);

  // A desk that is down is an error, not a fallback onto the computer.
  await desk.close();
  await assert.rejects(desktop.execute({ action: 'screenshot' }, { env }, ctx), /The screen is not running/);
});

test('a screen readiness probe recovers when its first DevTools connection stalls without answering', async t => {
  const root = await privateDir('omakase-sprites-probe-stall-');
  const bearer = 'd'.repeat(64);
  const desk = await fakeDesk(bearer);
  let attempts = 0;
  const stalled = [];
  const devtools = createHttpServer((request, response) => {
    if (++attempts === 1) { stalled.push(request.socket); return; }
    response.writeHead(404).end();
  });
  await new Promise(resolve => devtools.listen(0, '127.0.0.1', resolve));
  const api = await spritesStandIn(root, { guestEnv: { PI_DESKTOP_TOKEN: bearer }, relayArgs: ['--desk-port', String(desk.port)] });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(tuneSpritesBridges({ cdpPort: String(devtools.address().port), screenWaitMs: '3000' }));
  t.after(async () => {
    for (const socket of stalled) socket.destroy();
    await api.close();
    await desk.close();
    devtools.close();
  });
  const env = { id: 'sprites:ss-b4-c2s', exec: async () => { throw new Error('the desktop ran a command on the computer'); } };

  const result = await desktop.execute({ action: 'screenshot' }, { env }, ctx);
  assert.equal(result.output[0].text, 'captured (1280x800)');
  assert.ok(attempts >= 2, `expected probe to abort stalled attempt and retry, got ${attempts}`);
});

// The old relay destroys an AGENT-DESK connection with the action line still
// unread, which Linux answers with a reset about half the time (b1-c18: 17 of
// 32 calls). Here it always resets, after the hello.
test('on a Sprite made before AGENT-DESK, whose relay resets the connection, the desktop tool still runs the old desk.mjs there', async t => {
  const root = await privateDir('omakase-sprites-old-desk-reset-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const old = createTcpServer(socket => {
    socket.on('error', () => {});
    socket.once('data', () => setTimeout(() => socket.resetAndDestroy(), 20));
  });
  await new Promise(resolve => old.listen(0, '127.0.0.1', resolve));
  t.after(async () => { await api.close(); old.close(); });
  const ran = [];
  const env = { id: 'sprites:ss-b4-c4', exec: async (argv, options) => {
    ran.push(argv);
    options.onOutput(JSON.stringify({ ok: true, result: 'captured', width: 1280, height: 800, image_b64: 'iVBORw==' }), ctx, { stream: 'stdout' });
    return { ok: true, value: { exitCode: 0 } };
  } };
  await wakeSprite('ss-b4-c4');
  api.sprites.get('ss-b4-c4').port = old.address().port;
  const result = await desktop.execute({ action: 'screenshot' }, { env }, ctx);
  assert.equal(result.output[0].text, 'captured (1280x800)');
  assert.deepEqual(ran, [['node', '/opt/agent/desk.mjs', '{"action":"screenshot"}']]);

  // Only when the old way fails too is the screen not running.
  env.exec = async () => ({ ok: true, value: { exitCode: 1 } });
  await assert.rejects(desktop.execute({ action: 'screenshot' }, { env }, ctx), /The screen is not running/);
});

test('on a Sprite made before AGENT-DESK, whose relay closes it unanswered, the desktop tool runs the old desk.mjs there', async t => {
  const root = await privateDir('omakase-sprites-old-desk-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  // The old relay, as far as AGENT-DESK goes: it closes the connection.
  const old = createTcpServer(socket => socket.destroy());
  await new Promise(resolve => old.listen(0, '127.0.0.1', resolve));
  t.after(async () => { await api.close(); old.close(); });
  const ran = [];
  const env = { id: 'sprites:ss-b4-c3', exec: async (argv, options) => {
    ran.push(argv);
    options.onOutput(JSON.stringify({ ok: true, result: 'captured', width: 1280, height: 800, image_b64: 'iVBORw==' }), ctx, { stream: 'stdout' });
    return { ok: true, value: { exitCode: 0 } };
  } };
  await wakeSprite('ss-b4-c3');
  api.sprites.get('ss-b4-c3').port = old.address().port;
  const result = await desktop.execute({ action: 'screenshot' }, { env }, ctx);
  assert.equal(result.output[0].text, 'captured (1280x800)');
  assert.deepEqual(ran, [['node', '/opt/agent/desk.mjs', '{"action":"screenshot"}']]);
});

// An operator remakes a Sprite to rebuild it; one resized by hand keeps its memory.
test('a remade sprite keeps the old one\'s memory; one whose memory is not known gets the default', async t => {
  const root = await privateDir('omakase-sprites-remake-');
  const api = await spritesStandIn(root);
  t.after(() => api.close());
  const bridge = (...args) => new Promise(resolve => execFile(process.execPath, [BRIDGE, ...args],
    { env: { PATH: process.env.PATH, SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image } },
    (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout, stderr })));

  assert.equal((await bridge('ss-b8-c1', 'wake')).code, 0);
  await api.stop('ss-b8-c1');
  api.resize('ss-b8-c1', 4096);
  const remade = await bridge('ss-b8-c1', 'remake');
  assert.equal(remade.code, 0, remade.stderr);
  assert.deepEqual(api.log.filter(line => /^(POST \/v1\/sprites|DELETE)/.test(line)), ['POST /v1/sprites', 'DELETE /v1/sprites/ss-b8-c1', 'POST /v1/sprites']);
  assert.equal(api.sprites.get('ss-b8-c1').created.mem_mib, 4096);
  assert.equal(api.sprites.get('ss-b8-c1').state, 'running');
  assert.equal(remade.stdout.trim(), 'remade with 4096 MiB');

  const unknown = await bridge('ss-b8-c2', 'remake');
  assert.equal(unknown.code, 0, unknown.stderr);
  assert.equal(api.sprites.get('ss-b8-c2').created.mem_mib, 2048);
  assert.match(unknown.stdout, /2048 MiB \(the default: the platform reported no size\)/);

  // Given the agent's size, the remade Sprite is that size, whatever the old one's.
  api.resize('ss-b8-c1', 4096);
  const sized = await bridge('ss-b8-c1', 'remake', '--size', '4,8192,16384');
  assert.equal(sized.code, 0, sized.stderr);
  const { vcpu, mem_mib, disk_mib } = api.sprites.get('ss-b8-c1').created;
  assert.deepEqual({ vcpu, mem_mib, disk_mib }, { vcpu: 4, mem_mib: 8192, disk_mib: 16384 });
  assert.equal(sized.stdout.trim(), 'remade with 4 CPUs, 8192 MiB of memory and 16384 MiB of disk, as asked');
  for (const bad of [['--size', '4,8192'], ['--size'], ['--memory', '4096']])
    assert.notEqual((await bridge('ss-b8-c1', 'remake', ...bad)).code, 0, bad.join(' '));
});

// #60: the screen's scripts run as `browser`, through the relay's
// AGENT-BROWSER and the script-only spawner, so a sign-in passes through no
// process of the agent's. Here both spawners run as this machine's user.
test('a screen script runs through the relay\'s AGENT-BROWSER, with only its sign-in and DevTools\' address; anything else is refused', async t => {
  const root = await privateDir('omakase-sprites-browser-');
  const script = join(root, 'script.mjs');
  await writeFile(script, 'const { AGENT_CDP, AGENT_SIGN_IN, AGENT_SCREEN_ORIGINS, AGENT_SCREEN_SIGN_IN, OTHER, NODE_OPTIONS } = process.env;\n' +
    'const args = process.argv.slice(2);\n' +
    'const target = { origin: AGENT_SCREEN_ORIGINS && JSON.parse(AGENT_SCREEN_ORIGINS)[0], tab: "visit", root: "frame/doc", frames: ["frame/doc"] };\n' +
    'const reply = args[0] === "--screen-tab" ? { ok: true, check: "exact-origin-v1", target } :\n' +
    '  { ok: Boolean(AGENT_SIGN_IN || AGENT_SCREEN_SIGN_IN), filled: ["password"], url: "https://example.com/", seen: { AGENT_CDP, AGENT_SIGN_IN, OTHER, NODE_OPTIONS, args } };\n' +
    'process.stdout.write(JSON.stringify(reply) + "\\n");\n');
  // DevTools' port, held by this user, as cdp.mjs holds it on a Sprite.
  const devtools = createHttpServer((request, response) => response.end());
  await new Promise(resolve => devtools.listen(0, '127.0.0.1', resolve));
  const cdpToken = 'c'.repeat(64);
  const api = await spritesStandIn(root, { browserEnv: { SPRITE_SPAWN_SCRIPTS: script, SPRITE_CDP_TOKEN: cdpToken }, browserArgs: ['--cdp-port', String(devtools.address().port)] });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(tuneSpritesBridges({ cdpPort: String(devtools.address().port) }));
  t.after(async () => { await api.close(); devtools.close(); });

  let out = '';
  const ran = await screenScript('ss-b6-c1', ['node', script, 'one'], { env: { AGENT_SIGN_IN: '{"password":"made-up"}', OTHER: 'x', NODE_OPTIONS: '--require=/tmp/x.js' },
    onOutput: (text, _ctx, info) => { if (info.stream === 'stdout') out += text; } });
  // woke: the bridge made, so woke, the Sprite for this first call, and finds it running at the last.
  assert.deepEqual(ran, { ok: true, value: { exitCode: 0, woke: true } });
  assert.deepEqual(JSON.parse(out).seen, { AGENT_CDP: `http://127.0.0.1:${devtools.address().port}/${cdpToken}`, AGENT_SIGN_IN: '{"password":"made-up"}', args: ['one'] });

  // The sign-in tool goes this way, never through the agent's exec.
  const env = { id: 'sprites:ss-b6-c1', exec: async () => { throw new Error('the sign-in went through the agent\'s exec'); },
    onScreen: (argv, options, context) => screenScript('ss-b6-c1', argv.map(arg => arg === '/opt/agent/fill.mjs' ? script : arg), options, context) };
  const site = 'https://example.com/';
  const filled = await fillSignIn(async () => ({ sites: [site], username: 'maya', password: 'made-up' }), { callId: 'toolu_1' },
    { signIn: 'Portal', sites: [site], screenCheck: 'exact-origin-v1' }, { env }, {});
  assert.equal(filled.isError, undefined, JSON.stringify(filled));
  assert.match(filled.output[0].text, /^Filled the password for Portal on https:\/\/example\.com\//);

  // Anything but a listed script with node: closed, no exit line.
  for (const argv of [['sh', '-c', 'id'], ['node', '-e', 'console.log(1)'], ['node', join(root, 'other.mjs')]]) {
    const refused = await screenScript('ss-b6-c1', argv, {});
    assert.equal(refused.ok, false, JSON.stringify(argv));
  }

  // DevTools' port not held: no script runs, and the answer is a script's for no browser.
  await new Promise(resolve => devtools.close(resolve));
  out = '';
  const unheld = await screenScript('ss-b6-c1', ['node', script], { onOutput: (text, _ctx, info) => { if (info.stream === 'stdout') out += text; } });
  assert.deepEqual(unheld, { ok: true, value: { exitCode: 3, woke: false } });
  assert.equal(out, '');
});

test('a Sprite made before AGENT-BROWSER, whose relay closes it unanswered, is told apart from a connection that fails', async t => {
  const root = await privateDir('omakase-sprites-old-browser-');
  const api = await spritesStandIn(root);
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  // The old relay reads the hello and closes; nothing is left unread, so no reset.
  // Its key is right: like every relay, it starts the computer's daemon (AGENT-RELAY).
  const old = createTcpServer(socket => { socket.on('error', () => {}); socket.once('data', first =>
    first.toString('latin1').startsWith('AGENT-RELAY ') ? socket.end('{}\n') : socket.destroy()); });
  const broken = createTcpServer(socket => { socket.on('error', () => {}); socket.once('data', () => socket.resetAndDestroy()); });
  await new Promise(resolve => old.listen(0, '127.0.0.1', resolve));
  await new Promise(resolve => broken.listen(0, '127.0.0.1', resolve));
  t.after(async () => { await api.close(); old.close(); broken.close(); });
  await wakeSprite('ss-b6-c2');
  api.sprites.get('ss-b6-c2').port = old.address().port;
  assert.equal(await screenScript('ss-b6-c2', ['node', '/opt/agent/fill.mjs'], { env: { AGENT_SIGN_IN: '{}' } }), null);

  // Neither an old nor a broken relay can send credentials to the shell.
  const ran = [];
  const env = { id: 'sprites:ss-b6-c2', onScreen: (argv, options, context) => screenScript('ss-b6-c2', argv, options, context),
    exec: async (...args) => { ran.push(args); } };
  const useSignIn = () => fillSignIn(() => assert.fail('do not redeem without the screen'), { callId: 'toolu_1' },
    { signIn: 'Portal', sites: ['https://example.com/'], screenCheck: 'exact-origin-v1' }, { env }, {});
  assert.equal((await useSignIn()).isError, true);
  assert.deepEqual(ran, []);

  // A reset is a failure, never taken for an old relay: nothing goes the old way.
  api.sprites.get('ss-b6-c2').port = broken.address().port;
  const failed = await screenScript('ss-b6-c2', ['node', '/opt/agent/fill.mjs'], {});
  assert.equal(failed.ok, false);
  assert.notEqual(failed.error?.code, 'key_refused', 'a reset is a failure, never a refused key');
  assert.equal((await useSignIn()).isError, true);
  assert.deepEqual(ran, []);
});

test('wokenFirst reports wake failure through logError with class and sprite name only before starting the action', async () => {
  const reported = [];
  let errorCode = 'ETIMEDOUT';
  try {
    await deskAction('sw-fail-c1', { action: 'screenshot' }, {
      timeoutMs: 200,
      wake: async () => { throw Object.assign(new TypeError('wake_secret_canary'), { code: errorCode }); },
      logError: (line, opts) => reported.push({ line: String(line), category: opts?.category })
    });
  } catch {}
  assert.equal(reported.length, 1, JSON.stringify(reported));
  assert.equal(reported[0].category, 'sprite_wake_failed');
  assert.ok(reported[0].line.includes('sw-fail-c1') && reported[0].line.includes('TypeError: '), reported[0].line);
});

test('spritesComputers.env aborts link.info when its signal aborts mid-flight', async t => {
  const { promise: hit, resolve: markHit } = Promise.withResolvers();
  const server = createHttpServer((req, res) => { markHit(); });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  spritesEnv(t, { SPRITES_URL: `http://127.0.0.1:${server.address().port}`, SPRITES_TOKEN: 'synthetic-token', SPRITES_IMAGE: 'registry.example/agent:1' });
  const computers = spritesComputers({ token: 'synthetic-token', image: 'registry.example/agent:1', onLog: () => {} });
  t.after(() => { computers.close(); server.closeAllConnections?.(); server.close(); });
  const ac = new AbortController();
  const pending = computers.env('ss-c2-c1', undefined, { signal: ac.signal });
  pending.catch(() => {});
  await hit;
  ac.abort(new Error('cancel_c2'));
  const outcome = await Promise.race([
    pending.then(() => 'resolved', error => ({ rejected: error })),
    new Promise(resolve => setTimeout(() => resolve('hung'), 500))
  ]);
  assert.notEqual(outcome, 'hung', 'env() ignored abort signal');
  assert.equal(outcome.rejected?.code, 'aborted');
});
