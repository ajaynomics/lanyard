// A Sprite made from an older image gets this sidecar's guest files at its
// next start or make (agent/guest-files.mjs, sprites-bridge.mjs wake
// --guest-files), against the stand-in's copy of the platform's files:batch.
import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { join, dirname, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { validComputer, spritesComputers, wakeSprite, deskAction, tuneSpritesBridges } from '../computers.mjs';
import { desktop } from '../desktop.mjs';
import { GUEST_FILES, RESTART_FILES, guestBatches } from '../guest-files.mjs';
import { createRuntime } from '../runtime.mjs';
import { spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';

const AGENT = join(dirname(fileURLToPath(import.meta.url)), '..');
const VERSION = '/opt/agent/.guest-version';
// What Dockerfile.agent's COPY and chmod lines put on a Sprite, read off them
// here rather than from the code under test.
const EXPECTED = [
  ['/etc/xdg/openbox/rc.xml', 'guest/openbox-rc.xml', 420],
  ['/etc/chromium/policies/managed/agent.json', 'guest/chromium-policy.json', 420],
  ['/opt/agent/sprite-relay.mjs', 'sprite-relay.mjs', 420],
  ...['server.js', 'spawner.mjs', 'cdp.mjs', 'visit.mjs', 'fill.mjs', 'pay.mjs', 'answer.mjs', 'upload.mjs', 'forget.mjs', 'pdf-text.mjs',
    'payment-target.mjs', 'screenshot.mjs', 'forge-file.py'].map(file => [`/opt/agent/${file}`, `guest/${file}`, 420]),
  ['/opt/agent/entrypoint.sh', 'guest/entrypoint.sh', 493]
];

function spritesEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

async function standIn(t, prefix) {
  const api = await spritesStandIn(await privateDir(prefix), { guestFiles: true });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(() => api.close());
  return api;
}

// A stopped Sprite made from an older image: an older server.js and version.
async function oldSprite(api, name) {
  await wakeSprite(name);
  const { files } = api.sprites.get(name);
  files.set('/opt/agent/server.js', { content: Buffer.from('// an older desktop server\n'), mode: 420, owner: 'root:root' });
  files.set(VERSION, { content: Buffer.from('an older version\n'), mode: 420, owner: 'root:root' });
  await api.stop(name);
}

// Bytes compared with equals(), never deepEqual: a failing deepEqual formats a diff of every byte, and stalls.
const sameBytes = (actual, expected, label) =>
  assert.ok(Buffer.isBuffer(actual) && actual.equals(expected), `${label} differs: ${actual?.length} vs ${expected.length} bytes`);
const since = (api, mark, pattern) => api.log.slice(mark).filter(line => pattern.test(line));
const guestCalls = (api, name, mark = 0) => since(api, mark, new RegExp(`^(POST|GET) /v1/sprites/${name}/files`));
const text = (api, name, path) => api.sprites.get(name).files.get(path)?.content.toString('utf8');

test('an old computer gets the new guest files, then their version alone, at its start, and restarts once to load them', async t => {
  const api = await standIn(t, 'omakase-guest-old-');
  await oldSprite(api, 'ss-g1-c1');
  const said = [];
  const mark = api.log.length;
  await wakeSprite('ss-g1-c1', undefined, { guestFiles: true, onLog: line => said.push(line) });

  const { files, state } = api.sprites.get('ss-g1-c1');
  for (const [path, source, mode] of EXPECTED) {
    sameBytes(files.get(path)?.content, await readFile(join(AGENT, source)), path);
    assert.equal(files.get(path).mode, mode, path);
    assert.equal(files.get(path).owner, 'root:root', path);
  }
  assert.match(text(api, 'ss-g1-c1', VERSION), /^[0-9a-f]{64}\n$/);
  assert.equal(files.get(VERSION).mode, 420);
  assert.ok(![...files.keys()].some(path => path.startsWith('/etc/sprite/')), 'never the ready file');
  const calls = api.batches.filter(batch => batch.name === 'ss-g1-c1').map(batch => batch.paths);
  assert.deepEqual(calls.at(-1), [VERSION], 'the version last, in a call of its own');
  assert.deepEqual(calls[0], [VERSION], 'first marked as owing a restart, its server.js being older');
  assert.equal(text(api, 'ss-g1-c1', VERSION).length, 65);
  assert.deepEqual(calls.slice(1, -1).flat().sort(), EXPECTED.map(([path]) => path).sort(), 'every file once, between');
  assert.ok(calls.every(paths => paths.length <= 64));
  assert.deepEqual(since(api, mark, /^POST .*\/(start|stop)$/), ['POST /v1/sprites/ss-g1-c1/start', 'POST /v1/sprites/ss-g1-c1/stop', 'POST /v1/sprites/ss-g1-c1/start']);
  assert.equal(state, 'running');
  assert.deepEqual(said, []);

  // Up to date now: its next start reads the version and writes nothing.
  await api.stop('ss-g1-c1');
  const again = api.log.length;
  await wakeSprite('ss-g1-c1', undefined, { guestFiles: true });
  assert.deepEqual(guestCalls(api, 'ss-g1-c1', again), [`GET /v1/sprites/ss-g1-c1/files`]);
  assert.equal(since(api, again, /\/start$/).length, 1, 'no second restart');
});

// A wake reports the image Rails keeps for the Sprite (Conversation#sprite_image);
// one that refreshes the guest files restarts the Sprite, so the report is the
// record as it reads after that restart, not before it.
test('a wake that refreshes the guest files reports the image the platform records after the restart', async t => {
  const api = await standIn(t, 'omakase-guest-image-');
  await oldSprite(api, 'ss-g12-c1');
  const later = 'registry.example/acme/durable-assistants-agent:after-restart';
  // The record changes while the files are written, so only a read after the restart sees it.
  api.failWrite = name => { api.sprites.get(name).image = later; return false; };
  const mark = api.log.length;
  const made = await wakeSprite('ss-g12-c1', undefined, { guestFiles: true, onLog: () => {} });

  assert.equal(since(api, mark, /\/stop$/).length, 1, 'restarted for its files');
  assert.equal(made, later);
});

test('a failed write says so on one line, writes no version, and the computer still starts on its old files', async t => {
  const api = await standIn(t, 'omakase-guest-fail-');
  await oldSprite(api, 'ss-g2-c1');
  api.failWrite = (_name, path) => path === '/opt/agent/entrypoint.sh';
  const said = [];
  const mark = api.log.length;
  await wakeSprite('ss-g2-c1', undefined, { guestFiles: true, onLog: line => said.push(line) });

  assert.equal(said.length, 1);
  assert.equal(said[0].trim().split('\n').length, 1, 'one line');
  assert.match(said[0], /guest files not refreshed on ss-g2-c1, which starts on its old files: .*500 scp_write_failed.*\/opt\/agent\/entrypoint\.sh/);
  assert.doesNotMatch(text(api, 'ss-g2-c1', VERSION), /^[0-9a-f]{64}\n$/, 'no new version');
  assert.equal(since(api, mark, /\/stop$/).length, 0, 'no restart');
  assert.equal(api.sprites.get('ss-g2-c1').state, 'running');
});

test('a part-written set, with no version, is sent whole again at the next start', async t => {
  const api = await standIn(t, 'omakase-guest-retry-');
  await oldSprite(api, 'ss-g7-c1');
  api.failWrite = (_name, path) => path === '/opt/agent/entrypoint.sh';
  await wakeSprite('ss-g7-c1', undefined, { guestFiles: true, onLog: () => {} });
  assert.ok(text(api, 'ss-g7-c1', '/etc/xdg/openbox/rc.xml'), 'the first files were written');
  assert.equal(text(api, 'ss-g7-c1', VERSION), 'restart\n', 'its server.js still to load');

  await api.stop('ss-g7-c1');
  const mark = api.log.length;
  const written = [];
  api.failWrite = (_name, path) => { written.push(path); return false; };
  await wakeSprite('ss-g7-c1', undefined, { guestFiles: true, onLog: () => {} });
  assert.deepEqual(written.at(-1), VERSION, 'version written last');
  assert.deepEqual(written.slice(0, -1).sort(), EXPECTED.map(([path]) => path).sort(), 'every file, already written or not, then the version');
  assert.match(text(api, 'ss-g7-c1', VERSION), /^[0-9a-f]{64}\n$/);
  assert.equal(since(api, mark, /\/stop$/).length, 1);
});

test('a computer marked keep_image is left as its image made it; another is brought up to date', async t => {
  assert.deepEqual(validComputer({ provider: 'sprites', name: 'ss-g3', keepImage: true }), { provider: 'sprites', name: 'ss-g3', keepImage: true });
  for (const bad of [{ provider: 'sprites', name: 'ss-g3', keepImage: false }, { provider: 'sprites', name: 'ss-g3', keepImage: 'yes' },
    { provider: 'local', keepImage: true }, { provider: 'ssh', host: 'machine.example.test', user: 'jordan', folder: '/srv/work', keyring: 'agent-1', keepImage: true }])
    assert.equal(validComputer(bad), undefined, JSON.stringify(bad));

  const api = await standIn(t, 'omakase-guest-keep-');
  const cwd = await privateDir('omakase-guest-keep-bot-');
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image, idleMs: 400 } }, {
    ...scriptedProvider([message(call('bash', { command: 'true' }), { stopReason: 'toolUse' }), message('done'),
      message(call('bash', { command: 'true' }), { stopReason: 'toolUse' }), message('done')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {} });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const run = async (prefix, computer) => {
    const { id } = await runtime.create({ ...scope, requestId: `create-${prefix}` });
    await oldSprite(api, `${prefix}-c${id}`);
    const sub = await runtime.submit(id, { ...scope, requestId: `run-${prefix}`, content: 'hi',
      definition: definition({ computer: { provider: 'sprites', name: prefix, ...computer } }) });
    assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
    return `${prefix}-c${id}`;
  };

  const kept = await run('ss-g3', { keepImage: true });
  assert.deepEqual(guestCalls(api, kept), [], 'not read, not written');
  assert.equal(text(api, kept, '/opt/agent/server.js'), '// an older desktop server\n');
  assert.equal(text(api, kept, VERSION), 'an older version\n');

  const updated = await run('ss-g4', {});
  sameBytes(api.sprites.get(updated).files.get('/opt/agent/server.js').content, await readFile(join(AGENT, 'guest/server.js')), 'server.js');
  assert.match(text(api, updated, VERSION), /^[0-9a-f]{64}\n$/);
});

// A running Sprite at work, its files as an older image left them: each path in `older` holds older bytes.
async function runningOld(api, name, older) {
  await wakeSprite(name);
  const { files } = api.sprites.get(name);
  for (const [path, source, mode] of EXPECTED) files.set(path, { content: await readFile(join(AGENT, source)), mode, owner: 'root:root' });
  for (const path of older) files.set(path, { content: Buffer.from(`// older ${path}\n`), mode: 420, owner: 'root:root' });
  files.set(VERSION, { content: Buffer.from('an older version\n'), mode: 420, owner: 'root:root' });
  assert.equal(api.sprites.get(name).state, 'running');
}
const shipped = async path => readFile(join(AGENT, EXPECTED.find(([at]) => at === path)[1]));

test('a running Sprite with an older fill.mjs gets the new one at its next wake, with no restart', async t => {
  const api = await standIn(t, 'omakase-guest-running-');
  await runningOld(api, 'ss-g5-c1', ['/opt/agent/fill.mjs']);
  const mark = api.log.length;
  await wakeSprite('ss-g5-c1', undefined, { guestFiles: true, onLog: () => {} });
  sameBytes(api.sprites.get('ss-g5-c1').files.get('/opt/agent/fill.mjs').content, await shipped('/opt/agent/fill.mjs'), 'fill.mjs');
  assert.match(text(api, 'ss-g5-c1', VERSION), /^[0-9a-f]{64}\n$/);
  assert.deepEqual(since(api, mark, /\/(start|stop)$/), [], 'not restarted');
});

test('a running Sprite with an older server.js or relay restarts once, within the wake', async t => {
  const api = await standIn(t, 'omakase-guest-restart-');
  for (const [at, path] of ['/opt/agent/server.js', '/opt/agent/sprite-relay.mjs'].entries()) {
    const name = `ss-g6${at}-c1`;
    await runningOld(api, name, [path]);
    const mark = api.log.length;
    await wakeSprite(name, undefined, { guestFiles: true, onLog: () => {} });
    assert.deepEqual(since(api, mark, /\/(start|stop)$/), [`POST /v1/sprites/${name}/stop`, `POST /v1/sprites/${name}/start`], path);
    sameBytes(api.sprites.get(name).files.get(path).content, await shipped(path), path);
    assert.equal(api.sprites.get(name).state, 'running');
  }
});

test('a running Sprite whose version matches is read once and written nothing', async t => {
  const api = await standIn(t, 'omakase-guest-current-');
  await runningOld(api, 'ss-g8-c1', []);
  const { versionFile } = await guestBatches();
  api.sprites.get('ss-g8-c1').files.set(VERSION, { content: Buffer.from(versionFile.content_b64, 'base64'), mode: 420, owner: 'root:root' });
  const mark = api.log.length;
  await wakeSprite('ss-g8-c1', undefined, { guestFiles: true, onLog: () => {} });
  assert.deepEqual(guestCalls(api, 'ss-g8-c1', mark), ['GET /v1/sprites/ss-g8-c1/files'], 'only the version read');
  assert.deepEqual(since(api, mark, /\/(start|stop)$/), []);
});

// sprites-bridge.mjs counts a restart file it can't read as changed because a
// failed read has no bytes, which never match a shipped file that has some.
test('every restart file ships with bytes, so one the Sprite cannot read counts as changed', async () => {
  const { batches } = await guestBatches();
  const shipped = new Map(batches.flat().map(file => [file.path, Buffer.from(file.content_b64, 'base64')]));
  assert.deepEqual([...RESTART_FILES].sort(), ['/opt/agent/server.js', '/opt/agent/sprite-relay.mjs']);
  for (const path of RESTART_FILES) assert.ok(shipped.get(path)?.length > 0, path);
});

test('a refresh writes only the shipped guest files: the workspace, memory and sessions stay byte for byte', async t => {
  const api = await standIn(t, 'omakase-guest-only-');
  await runningOld(api, 'ss-g9-c1', ['/opt/agent/server.js', '/opt/agent/fill.mjs']);
  const theirs = ['/home/sprite/workspace/notes.md', '/home/sprite/.pi/memory/people.md', '/home/sprite/.pi/sessions/one.jsonl'];
  const { files } = api.sprites.get('ss-g9-c1');
  for (const path of theirs) files.set(path, { content: Buffer.from(`kept ${path}\n`), mode: 384, owner: 'sprite:sprite' });
  const before = new Map(theirs.map(path => [path, { ...files.get(path), content: Buffer.from(files.get(path).content) }]));
  await wakeSprite('ss-g9-c1', undefined, { guestFiles: true, onLog: () => {} });
  for (const path of theirs) {
    const { content, ...rest } = api.sprites.get('ss-g9-c1').files.get(path);
    sameBytes(content, before.get(path).content, path);
    assert.deepEqual(rest, { mode: before.get(path).mode, owner: before.get(path).owner }, path);
  }
  const allowed = new Set([...EXPECTED.map(([path]) => path), VERSION]);
  const written = api.batches.filter(batch => batch.name === 'ss-g9-c1').flatMap(batch => batch.paths);
  assert.ok(written.length > 0 && written.every(path => allowed.has(path)), written.join(', '));
});

test('a path outside /opt/agent, Chromium\'s managed policies and openbox\'s folder is refused, however it is spelt', async () => {
  const { allowedPath, guestBatches, GUEST_FILES, BATCH } = await import('../guest-files.mjs');
  for (const path of ['/opt/agent/server.js', '/opt/agent/.guest-version', '/etc/chromium/policies/managed/agent.json', '/etc/xdg/openbox/rc.xml'])
    assert.equal(allowedPath(path), true, path);
  for (const path of ['/opt/agent/../../root/.ssh/authorized_keys', '/opt/agent/../agentx', '/opt/agent/./x', '/opt/agent//x', '/opt/agent',
    '/opt/agent/', '/opt/agentx/x', '/home/agent/.bashrc', '/root/.ssh/authorized_keys', '/etc/sudoers.d/agent', '/etc/sprite/ready',
    '/etc/sprite/environment', '/usr/local/bin/pi-env', '/home/agent/.local/share/keyrings/login.keyring', '/etc/xdg/openbox/../../passwd',
    'opt/agent/x', '/opt/agent/x\n/root', '', null])
    assert.equal(allowedPath(path), false, String(path));
  await assert.rejects(guestBatches([...GUEST_FILES, { path: '/opt/agent/../../root/.ssh/authorized_keys', source: 'guest/server.js', mode: 420 }]),
    /outside the allowed folders/);
  // Every file the image installs is inside, in calls the platform takes.
  assert.ok(GUEST_FILES.every(file => allowedPath(file.path)));
  assert.ok(BATCH <= 64);
  const { batches, versionFile } = await guestBatches();
  assert.ok(batches.every(files => files.length <= BATCH));
  assert.deepEqual(Object.keys(versionFile).sort(), ['content_b64', 'mode', 'owner', 'path']);
});

test('entrypoint.sh arrives executable (mode 493, 0755), the rest as the image has them (420, 0644)', async t => {
  const api = await standIn(t, 'omakase-guest-modes-');
  await oldSprite(api, 'ss-g6-c1');
  await wakeSprite('ss-g6-c1', undefined, { guestFiles: true, onLog: () => {} });
  const { files } = api.sprites.get('ss-g6-c1');
  assert.equal(files.get('/opt/agent/entrypoint.sh')?.mode, 493);
  assert.equal(files.get('/opt/agent/forge-file.py')?.mode, 420);
  assert.equal(files.get('/etc/chromium/policies/managed/agent.json')?.mode, 420);
  assert.equal(files.get('/etc/xdg/openbox/rc.xml')?.mode, 420);
});

// Dockerfile.agent's stages, each a list of its instructions, continued lines joined.
async function dockerStages() {
  const lines = (await readFile(join(AGENT, '..', 'Dockerfile.agent'), 'utf8')).replace(/\\\n/g, ' ').split('\n')
    .filter(line => line.trim() && !line.startsWith('#'));
  const stages = new Map();
  let current;
  for (const line of lines) {
    const from = /^FROM \S+ AS (\S+)$/.exec(line);
    if (from) stages.set(current = from[1], []);
    else if (current) stages.get(current).push(line);
  }
  return stages;
}
// A COPY's flags, sources and destination.
function copied(line) {
  const words = line.split(/\s+/).slice(1);
  const flags = Object.fromEntries(words.filter(word => word.startsWith('--')).map(word => word.slice(2).split('=')));
  const paths = words.filter(word => !word.startsWith('--'));
  return { flags, sources: paths.slice(0, -1), destination: paths.at(-1) };
}
const glob = pattern => new RegExp(`^${pattern.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '[^/]*')}$`);

// What the computer stage lays out from the repository, read off its lines in
// order: each COPY from the build context gives a path its source and its
// --chmod, and each later RUN's `chmod <mode> <paths>` the mode of every
// path it names, globs included. A path left at the build context's mode is null.
async function imageLayout() {
  const layout = new Map();
  for (const line of (await dockerStages()).get('computer')) {
    if (line.startsWith('COPY ')) {
      const { flags, sources, destination } = copied(line);
      if (flags.from) continue;
      for (const source of sources) {
        assert.match(source, /^agent\/[^*]+[^/]$/, `a guest file is one named file under agent/: ${line}`);
        layout.set(destination.endsWith('/') ? destination + posix.basename(source) : destination,
          { source: source.slice('agent/'.length), mode: flags.chmod ? parseInt(flags.chmod, 8) : null });
      }
    }
    if (line.startsWith('RUN ')) for (const [, mode, targets] of line.matchAll(/\bchmod (\d+) ([^&;|]+)/g))
      for (const target of targets.trim().split(/\s+/))
        for (const [path, file] of layout) if (glob(target).test(path)) file.mode = parseInt(mode, 8);
  }
  return layout;
}

// Fresh from the image or refreshed, a Sprite's guest files are the same: the
// set Dockerfile.agent copies, each byte for byte, at its mode.
test('a refreshed Sprite has exactly the files, bytes and modes Dockerfile.agent lays out', async t => {
  const layout = await imageLayout();
  assert.ok(layout.size > 10, 'the Dockerfile was read');
  for (const [path, { mode }] of layout) assert.equal(typeof mode, 'number', `${path}'s mode is set by Dockerfile.agent, not the build context`);
  assert.deepEqual(GUEST_FILES.map(file => [file.path, { source: file.source, mode: file.mode }]).sort(), [...layout].sort(),
    'GUEST_FILES is what the image copies, at its modes');

  const api = await standIn(t, 'omakase-guest-layout-');
  await oldSprite(api, 'ss-g9-c1');
  await wakeSprite('ss-g9-c1', undefined, { guestFiles: true });
  const { files } = api.sprites.get('ss-g9-c1');
  assert.deepEqual([...files.keys()].filter(path => path !== VERSION).sort(), [...layout.keys()].sort(), 'every file, and no other');
  for (const [path, { source, mode }] of layout) {
    sameBytes(files.get(path).content, await readFile(join(AGENT, source)), path);
    assert.equal(files.get(path).mode, mode, path);
  }
});

// The folders the computer stage's COPY lines make, each at the mode it is
// made with, read off its lines in order: a COPY --chmod makes a folder it
// creates at that same mode (BuildKit), so 644 for the files leaves their
// folder 644 too, until a later RUN's `chmod <mode> <folder>`. A folder
// made by a COPY without --chmod is 755.
async function imageFolders() {
  const folders = new Map();
  for (const line of (await dockerStages()).get('computer')) {
    if (line.startsWith('COPY ')) {
      const { flags, destination } = copied(line);
      const folder = destination.endsWith('/') ? destination.slice(0, -1) : posix.dirname(destination);
      if (!folders.has(folder)) folders.set(folder, flags.chmod ? parseInt(flags.chmod, 8) : 0o755);
    }
    if (line.startsWith('RUN ')) for (const [, mode, targets] of line.matchAll(/\bchmod (\d+) ([^&;|]+)/g))
      for (const target of targets.trim().split(/\s+/)) if (folders.has(target)) folders.set(target, parseInt(mode, 8));
  }
  return folders;
}

// The screen's Chromium runs as `browser`, which owns nothing under
// /opt/agent: a folder it cannot enter is a guest file it cannot read
// (15 Dec 2026, a folder at 644 held Chromium at a dialog).
test('every folder the computer image copies guest files into can be entered and read by the screen\'s browser', async () => {
  const folders = await imageFolders();
  assert.ok(folders.has('/opt/agent'), 'the Dockerfile was read');
  assert.ok(!folders.has('/opt/agent/mask'), 'no mask extension');
  const closed = [...folders].filter(([, mode]) => (mode & 0o005) !== 0o005).map(([folder, mode]) => `${folder} ${mode.toString(8)}`);
  assert.deepEqual(closed, [], 'folders other users cannot enter and list');
});

// An image without the mask folder still boots: under set -eu, the old
// chmod of it would end the boot.
test('the entrypoint does not touch a mask folder', async () => {
  const entrypoint = await readFile(join(AGENT, 'guest', 'entrypoint.sh'), 'utf8');
  assert.ok(!entrypoint.includes('$GUEST/mask'));
});

// A Sprite made from the image has the version its files would get, so its
// first start finds it current and is not restarted.
test('the image writes the version the sidecar computes, from the same files, after all of them', async t => {
  const { version, versionFile } = await guestBatches();
  const { stdout } = await promisify(execFile)(process.execPath, [join(AGENT, 'guest-files.mjs'), '--version'], { cwd: '/' });
  assert.equal(stdout, `${version}\n`);
  assert.equal(Buffer.from(versionFile.content_b64, 'base64').toString('utf8'), stdout);

  const stages = await dockerStages();
  const build = stages.get('guest-version');
  assert.ok(build, 'a guest-version stage');
  assert.equal(build.filter(line => line.startsWith('RUN ')).join('\n'), 'RUN node guest-files.mjs --version > /guest-version');
  // Each file the version covers lies there where guest-files.mjs reads it.
  const there = new Map();
  for (const { sources, destination } of build.filter(line => line.startsWith('COPY ')).map(copied))
    for (const source of sources) there.set(source, posix.normalize(destination.endsWith('/') && !source.endsWith('/') ? destination + posix.basename(source) : destination));
  const lies = file => [...there].some(([source, at]) => source === `agent/${file}` ? at === file :
    source.endsWith('/') && `agent/${file}`.startsWith(source) && posix.join(at, `agent/${file}`.slice(source.length)) === file);
  for (const file of ['guest-files.mjs', ...GUEST_FILES.map(file => file.source)]) assert.ok(lies(file), `${file} is copied for the version`);

  const computer = stages.get('computer');
  const at = computer.findIndex(line => line.startsWith('COPY ') && copied(line).flags.from === 'guest-version');
  assert.deepEqual(copied(computer[at]), { flags: { from: 'guest-version', chmod: '644' }, sources: ['/guest-version'], destination: VERSION });
  const last = computer.findLastIndex(line => (line.startsWith('COPY ') && !copied(line).flags.from) || /^RUN .*\bchmod /.test(line));
  assert.ok(at > last, 'after every guest file and chmod');
});

// A refresh's restart would cut a desktop action or screen script on the
// Sprite. One waits for a wake in flight, and a wake that finds one under way
// leaves the files to the Sprite's next start.
async function deskStandIn(t, prefix) {
  const devtools = createServer((_request, response) => response.writeHead(404).end());
  const bearer = 'd'.repeat(64);
  let api;
  const desk = createServer((_request, response) => {
    api.log.push('DESK');
    response.end(JSON.stringify({ ok: true, result: 'captured', width: 1280, height: 800, image_b64: 'iVBORw==' }));
  });
  await Promise.all([devtools, desk].map(server => new Promise(resolve => server.listen(0, '127.0.0.1', resolve))));
  api = await spritesStandIn(await privateDir(prefix), { guestFiles: true,
    guestEnv: { PI_DESKTOP_TOKEN: bearer }, relayArgs: ['--desk-port', String(desk.address().port)] });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(tuneSpritesBridges({ cdpPort: String(devtools.address().port), screenWaitMs: '15000' }));
  t.after(async () => {
    await api.close();
    for (const server of [devtools, desk]) await new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); });
  });
  return api;
}

test('a desktop action asked for while a wake refreshes the guest files waits for the restart, then acts', async t => {
  const api = await deskStandIn(t, 'omakase-guest-desk-after-');
  await oldSprite(api, 'ss-g10-c1');
  const mark = api.log.length;
  const waking = wakeSprite('ss-g10-c1', undefined, { guestFiles: true, onLog: () => {} });
  const answer = await deskAction('ss-g10-c1', { action: 'screenshot' });
  await waking;
  assert.equal(JSON.parse(answer).result, 'captured');
  const seen = api.log.slice(mark).filter(line => /\/(start|stop)$|^DESK$/.test(line));
  assert.deepEqual(seen, ['POST /v1/sprites/ss-g10-c1/start', 'POST /v1/sprites/ss-g10-c1/stop', 'POST /v1/sprites/ss-g10-c1/start', 'DESK'],
    'the action after the restart, never cut by it');
  assert.match(text(api, 'ss-g10-c1', VERSION), /^[0-9a-f]{64}\n$/);
});

test('a wake that finds a desktop action under way leaves the guest files to the Sprite\'s next start, and says so', async t => {
  const api = await deskStandIn(t, 'omakase-guest-desk-before-');
  await oldSprite(api, 'ss-g11-c1');
  const mark = api.log.length;
  const acting = deskAction('ss-g11-c1', { action: 'screenshot' });
  const said = [];
  const waking = wakeSprite('ss-g11-c1', undefined, { guestFiles: true, onLog: line => said.push(line) });
  const [answer] = await Promise.all([acting, waking]);
  assert.equal(JSON.parse(answer).result, 'captured');
  assert.match(said.join(''), /^sprites-bridge: guest files not checked on ss-g11-c1: a desktop action or screen script is under way\n/);
  assert.deepEqual(since(api, mark, /\/stop$|files:batch$/), [], 'nothing written, no restart');
  assert.equal(text(api, 'ss-g11-c1', VERSION), 'an older version\n');

  await api.stop('ss-g11-c1');
  await wakeSprite('ss-g11-c1', undefined, { guestFiles: true, onLog: () => {} });
  assert.match(text(api, 'ss-g11-c1', VERSION), /^[0-9a-f]{64}\n$/);
});

// The conversation's env outlives its Sprite's sleep: a desktop action or
// screen script through it may be what starts the Sprite again (b5, 2026-12).
// That start is the sidecar's own, so it brings the guest files first, as a
// wake does; one marked keep_image is left, and a running one never restarted.
test('the desktop tool or a screen script that starts a stopped old Sprite brings its guest files first, restarting once', async t => {
  const api = await deskStandIn(t, 'omakase-guest-desk-start-');
  const computers = spritesComputers({ idleMs: 400, token: api.token, image: api.image, onLog: () => {} });
  t.after(() => computers.close());
  const asleep = async (name, keepImage) => {
    const env = await computers.env(name, undefined, { keepImage });
    const { files } = api.sprites.get(name);
    files.set('/opt/agent/server.js', { content: Buffer.from('// an older desktop server\n'), mode: 420, owner: 'root:root' });
    files.set(VERSION, { content: Buffer.from('an older version\n'), mode: 420, owner: 'root:root' });
    await api.stop(name);
    return env;
  };
  const seen = (name, mark) => since(api, mark, new RegExp(`^POST /v1/sprites/${name}/(start|stop)$|^DESK$`)).map(line => line.replace(/.*\//, ''));

  const env = await asleep('ss-g13-c1');
  let mark = api.log.length;
  const answer = await desktop.execute({ action: 'screenshot' }, { env }, ctx);
  assert.equal(answer.output[0].text, 'captured (1280x800)');
  assert.deepEqual(seen('ss-g13-c1', mark), ['start', 'stop', 'start', 'DESK'], 'refreshed and restarted before the action');
  assert.match(text(api, 'ss-g13-c1', VERSION), /^[0-9a-f]{64}\n$/);
  sameBytes(api.sprites.get('ss-g13-c1').files.get('/opt/agent/server.js').content, await readFile(join(AGENT, 'guest/server.js')), 'server.js');

  mark = api.log.length;
  await desktop.execute({ action: 'screenshot' }, { env }, ctx);
  assert.deepEqual(seen('ss-g13-c1', mark), ['DESK'], 'a running Sprite is not restarted');

  const scripted = await asleep('ss-g14-c1');
  mark = api.log.length;
  await scripted.onScreen(['node', '/opt/agent/visit.mjs', 'https://example.com/'], { timeout: 5 }, ctx);
  assert.deepEqual(seen('ss-g14-c1', mark), ['start', 'stop', 'start']);
  assert.match(text(api, 'ss-g14-c1', VERSION), /^[0-9a-f]{64}\n$/);

  const kept = await asleep('ss-g15-c1', true);
  mark = api.log.length;
  await desktop.execute({ action: 'screenshot' }, { env: kept }, ctx);
  assert.deepEqual(seen('ss-g15-c1', mark), ['start', 'DESK'], 'kept: started, never refreshed');
  assert.equal(text(api, 'ss-g15-c1', VERSION), 'an older version\n');
});

// An install-managed SSH computer keeps a Sprite beside it for its screen
// (b5, 2026-12): its desktop tool reaches that Sprite by name and never makes
// it, and was what started it after it slept, on its old files. Now a start
// it makes brings them first, as a wake does, when Rails' grant says the image
// is not kept; one marked keep_image, or unsaid, is left; a running old one
// is brought up to date too; a missing one is still not made.
test('the retained desktop tool that starts a stopped old kept Sprite brings its guest files first; kept, unsaid, running or missing are left', async t => {
  const api = await deskStandIn(t, 'omakase-guest-retained-');
  const cwd = await privateDir('omakase-guest-retained-bot-');
  const sshDir = await privateDir('omakase-guest-retained-ssh-');
  const ring = join(sshDir, 'configured', 'configured-review');
  await mkdir(ring, { recursive: true, mode: 0o700 });
  for (const file of ['id_ed25519', 'known_hosts']) await writeFile(join(ring, file), 'never read: nothing here runs on SSH\n', { mode: 0o600 });
  // keepImage as Rails grants it, by conversation; absent is an older Rails.
  const kept = new Map();
  const computer = { provider: 'ssh', host: 'work.example.test', user: 'runner', folder: '/srv/work/agent', keyring: 'configured-review', retainedBrowser: true };
  const { retainedBrowser: _, provider: __, ...configuredSsh } = computer;
  const shots = () => [message(call('desktop', { action: 'screenshot' }), { stopReason: 'toolUse' }), message('done')];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image, idleMs: 400 }, ssh: { dir: sshDir } }, {
    ...scriptedProvider(Array.from({ length: 6 }, shots).flat()),
    authorize: async scope => ({ actorId: scope.actorId, workspaceId: scope.workspaceId, allowed: true, cwd,
      ...(scope.configuredSsh === true ? { configuredSsh } : {}),
      ...(scope.retainedBrowser === true ? { retainedBrowser: { prefix: 'ss-g16', conversationId: scope.conversationId,
        ...(kept.has(scope.conversationId) ? { keepImage: kept.get(scope.conversationId) } : {}) } } : {}) }),
    invoke: railsStandIn().invoke, onComputerLog: () => {} });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const conversation = async (requestId, keepImage) => {
    const { id } = await runtime.create({ ...scope, requestId });
    if (keepImage !== undefined) kept.set(String(id), keepImage);
    return { id, name: `ss-g16-c${id}` };
  };
  const screenshot = async ({ id }, requestId) => {
    const sub = await runtime.submit(id, { ...scope, requestId, content: 'Look at the screen', definition: definition({ computer }) });
    assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
    const { entries } = await runtime.entries(id, scope);
    return JSON.stringify(entries.filter(entry => entry.role === 'toolResult').at(-1));
  };
  const seen = (name, mark) => since(api, mark, new RegExp(`^POST /v1/sprites/${name}/(start|stop)$|^DESK$`)).map(line => line.replace(/.*\//, ''));

  const stale = await conversation('create-stale', false);
  await oldSprite(api, stale.name);
  let mark = api.log.length;
  assert.match(await screenshot(stale, 'run-stale'), /captured \(1280x800\)/);
  assert.deepEqual(seen(stale.name, mark), ['start', 'stop', 'start', 'DESK'], 'refreshed and restarted once, before the action');
  assert.match(text(api, stale.name, VERSION), /^[0-9a-f]{64}\n$/);
  sameBytes(api.sprites.get(stale.name).files.get('/opt/agent/server.js').content, await readFile(join(AGENT, 'guest/server.js')), 'server.js');

  mark = api.log.length;
  assert.match(await screenshot(stale, 'run-stale-again'), /captured \(1280x800\)/);
  assert.deepEqual(seen(stale.name, mark), ['DESK'], 'running and current: not restarted');
  assert.deepEqual(guestCalls(api, stale.name, mark), [`GET /v1/sprites/${stale.name}/files`], 'running and current: its version read, nothing written');

  // Every wake brings its files: an old one already running gets them, restarting once for its server.js.
  const running = await conversation('create-running', false);
  await oldSprite(api, running.name);
  await wakeSprite(running.name);
  mark = api.log.length;
  assert.match(await screenshot(running, 'run-running'), /captured \(1280x800\)/);
  assert.deepEqual(seen(running.name, mark), ['stop', 'start', 'DESK'], 'an old one already running restarts once, before the action');
  assert.match(text(api, running.name, VERSION), /^[0-9a-f]{64}\n$/);

  for (const [label, keepImage] of [['kept', true], ['unsaid', undefined]]) {
    const left = await conversation(`create-${label}`, keepImage);
    await oldSprite(api, left.name);
    mark = api.log.length;
    assert.match(await screenshot(left, `run-${label}`), /captured \(1280x800\)/);
    assert.deepEqual(seen(left.name, mark), ['start', 'DESK'], `${label}: started, never refreshed`);
    assert.deepEqual(guestCalls(api, left.name, mark), [], `${label}: not read, not written`);
    assert.equal(text(api, left.name, VERSION), 'an older version\n');
  }

  const missing = await conversation('create-missing', false);
  mark = api.log.length;
  assert.match(await screenshot(missing, 'run-missing'), /The retained screen is unavailable\./);
  assert.equal(api.sprites.has(missing.name), false, 'not made');
  assert.deepEqual(since(api, mark, /^POST \/v1\/sprites$/), [], 'never asked to make one');
  assert.deepEqual(since(api, mark, /^DESK$/), []);
});

// Relative JS/MJS imports inside guest files: if a refresh fails between batch
// calls, an importer that already landed would crash on startup when its new
// dependency was in a later batch.
function relativeImports(source) {
  const targets = [];
  for (const match of source.matchAll(/(?:from|\bimport(?:\s*\()?)\s*['"](\.[^'"]+)['"]/g)) targets.push(match[1]);
  return targets;
}

test('a guest refresh cut short after the first call leaves every import on the Sprite resolvable', async t => {
  const api = await standIn(t, 'omakase-guest-partial-');
  await oldSprite(api, 'ss-g17-c1');
  // Simulate an older Sprite image that does not yet have newly added helper modules.
  const sprite = api.sprites.get('ss-g17-c1');
  sprite.files.delete('/opt/agent/screenshot.mjs');
  sprite.files.delete('/opt/agent/payment-target.mjs');
  sprite.files.set('/opt/agent/visit.mjs', { content: Buffer.from('// older visit.mjs without helper imports\n'), mode: 420, owner: 'root:root' });
  sprite.files.set('/opt/agent/pay.mjs', { content: Buffer.from('// older pay.mjs without helper imports\n'), mode: 420, owner: 'root:root' });

  const { batches } = await guestBatches();
  assert.ok(batches.length >= 2, 'need multiple batches to test a partial refresh');
  const secondBatchFirstPath = batches[1][0].path;
  api.failWrite = (_name, path) => path === secondBatchFirstPath;

  await wakeSprite('ss-g17-c1', undefined, { guestFiles: true, onLog: () => {} });
  assert.doesNotMatch(text(api, 'ss-g17-c1', VERSION), /^[0-9a-f]{64}\n$/, 'no version on partial refresh');

  for (const [path, entry] of sprite.files) {
    if (!/\.(?:m?js)$/.test(path)) continue;
    const source = entry.content.toString('utf8');
    for (const spec of relativeImports(source)) {
      const target = posix.normalize(posix.join(posix.dirname(path), spec));
      assert.ok(sprite.files.has(target), `partial refresh left ${path} importing missing ${target}`);
    }
  }
});

test('guestBatches delivers side-effect relative imports in an earlier batch than their importer', async () => {
  const dir = await privateDir('omakase-guest-side-effect-');
  const files = [
    ['/opt/agent/entry.mjs', 'entry.mjs', "import './side-effect.js';\nimport \"./second.mjs\";\nconsole.log('ready');\n"],
    ['/opt/agent/side-effect.js', 'side-effect.js', 'globalThis.loaded = true;\n'],
    ['/opt/agent/second.mjs', 'second.mjs', 'export const ok = true;\n']
  ];
  for (const [, name, body] of files) await writeFile(join(dir, name), body);
  const specs = files.map(([path, name]) => ({ path, source: relative(AGENT, join(dir, name)), mode: 0o644 }));

  const { batches } = await guestBatches(specs);
  const batchOf = new Map();
  batches.forEach((batch, index) => { for (const file of batch) batchOf.set(file.path, index); });

  assert.ok(batchOf.get('/opt/agent/side-effect.js') < batchOf.get('/opt/agent/entry.mjs'),
    `expected side-effect.js in an earlier batch than entry.mjs, got ${JSON.stringify(batches.map(b => b.map(f => f.path)))}`);
  assert.ok(batchOf.get('/opt/agent/second.mjs') < batchOf.get('/opt/agent/entry.mjs'),
    `expected second.mjs in an earlier batch than entry.mjs, got ${JSON.stringify(batches.map(b => b.map(f => f.path)))}`);
});
