import assert from 'node:assert/strict';
import test from 'node:test';
import { spawn, spawnSync } from 'node:child_process';
import { connect, createServer } from 'node:net';
import { writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { privateDir } from './processes.mjs';

// What a Sprite's guest programs are told only by the tests (a shorter wait, a
// stand-in's port, path or browser, Chromium without its sandbox) is an
// argument, never a setting in the environment, and agent/guest/entrypoint.sh
// passes none (the #1498 class). A wrong one is
// refused, saying why, before the program starts anything.
const AGENT = join(dirname(fileURLToPath(import.meta.url)), '..');
const CDP = join(AGENT, 'guest', 'cdp.mjs');
const SPAWNER = join(AGENT, 'guest', 'spawner.mjs');
const UPLOAD = join(AGENT, 'guest', 'upload.mjs');
const RELAY = join(AGENT, 'sprite-relay.mjs');
// cdp.mjs refuses root and CI runs as root, so it is told it is not; the
// spawner and the relay are told --allow-root, as every test tells them.
const NOT_ROOT = 'data:text/javascript,process.getuid=()=>1000';

const refused = (file, args, env = {}) => {
  const run = spawnSync(process.execPath, ['--import', NOT_ROOT, file, ...args],
    { env: { PATH: process.env.PATH, ...env }, encoding: 'utf8', timeout: 10000 });
  return [run.status, run.stderr];
};

test('cdp.mjs refuses an unknown, repeated or malformed argument', () => {
  const env = { SPRITE_CDP_TOKEN: 'c'.repeat(64) };
  for (const [args, said] of [
    [['--sandbox'], 'cdp: unknown argument --sandbox'],
    [['--no-sandbox', '--no-sandbox'], 'cdp: --no-sandbox is given twice'],
    [['--port', '9222', '--port', '9223'], 'cdp: --port is given twice'],
    [['--port', 'x'], 'cdp: --port needs a port'],
    [['--port', '65536'], 'cdp: --port needs a port'],
    [['--port'], 'cdp: --port needs a port'],
    [['--restart-ms', '0'], 'cdp: --restart-ms needs a whole number of milliseconds'],
    [['--healthy-ms', '1.5'], 'cdp: --healthy-ms needs a whole number of milliseconds'],
    [['--start-ms', 'soon'], 'cdp: --start-ms needs a whole number of milliseconds'],
    [['--chromium', 'chromium'], 'cdp: --chromium needs an absolute path']
  ]) assert.deepEqual(refused(CDP, args, env), [1, `${said}\n`], args.join(' '));
});

test('the spawner refuses an unknown, repeated or malformed argument', async () => {
  const dir = await privateDir('guest-arguments-');
  const env = { HOME: dir, SPRITE_SPAWN_SOCKET: join(dir, 'agent.sock') };
  for (const [args, said] of [
    [['--pi-env', '/bin/true', '--pi-env', '/bin/true'], 'spawner: --pi-env is given twice'],
    [['--pi-env', 'pi-env'], 'spawner: --pi-env needs an absolute path'],
    [['--shared'], 'spawner: --shared needs an absolute path'],
    [['--cdp-port', '0'], 'spawner: --cdp-port needs a port'],
    [['--cdp-port', '70000'], 'spawner: --cdp-port needs a port'],
    [['--shared=/tmp'], 'spawner: unknown argument --shared=/tmp']
  ]) assert.deepEqual(refused(SPAWNER, ['--allow-root', ...args], env), [1, `${said}\n`], args.join(' '));
});

test('the relay refuses an unknown, repeated or malformed argument', () => {
  const env = { SPRITE_RELAY_SECRET: 'x'.repeat(32), PORT: '0' };
  for (const [args, said] of [
    [['--desk-port', 'x'], 'sprite-relay: --desk-port needs a port'],
    [['--screen-port', '0'], 'sprite-relay: --screen-port needs a port'],
    [['--screen-port', '6080', '--screen-port', '6081'], 'sprite-relay: --screen-port is given twice'],
    [['--cdp-port', '9222'], 'sprite-relay: unknown argument --cdp-port']
  ]) assert.deepEqual(refused(RELAY, ['--allow-root', ...args], env), [1, `${said}\n`], args.join(' '));
});

// The shared folder is the one place upload.mjs takes a file from. Its
// spawner names it; whoever asks for an upload never can.
test('upload.mjs takes exactly --shared <folder>, and nothing else', () => {
  for (const args of [[], ['--shared'], ['--shared', 'browser-files'], ['--shared=/home/agent/browser-files'],
    ['--shared', '/home/agent/browser-files', '--shared', '/etc'], ['--shared', '/home/agent/browser-files', 'extra']]) {
    assert.deepEqual(refused(UPLOAD, args, { AGENT_UPLOAD: JSON.stringify({ field: 'File', path: 'a.pdf' }) }),
      [1, 'upload: takes one argument, --shared <folder>\n'], JSON.stringify(args));
  }
});

// The spawner runs as it does on a Sprite: as this user (--allow-root when CI
// runs as root), told DevTools' port, which a listener of this user's holds, so
// it really runs the script it is asked for. A stand-in named upload.mjs says
// its arguments.
test('the browser\'s spawner refuses a caller\'s own argument to upload.mjs, and passes its own --shared, only', async t => {
  const dir = await privateDir('guest-arguments-');
  const socket = join(dir, 'browser.sock'), shared = join(dir, 'shared'), upload = join(dir, 'upload.mjs');
  await writeFile(upload, 'process.stdout.write(JSON.stringify(process.argv.slice(2)) + "\\n");\n');
  const devtools = createServer();
  await new Promise(resolve => devtools.listen(0, '127.0.0.1', resolve));
  t.after(() => devtools.close());
  const asRoot = process.getuid?.() === 0 ? ['--allow-root'] : [];
  const spawner = spawn(process.execPath, [SPAWNER, ...asRoot, '--cdp-port', String(devtools.address().port), '--shared', shared], {
    env: { PATH: process.env.PATH, HOME: dir, USER: 'browser', SPRITE_SPAWN_SOCKET: socket, SPRITE_SPAWN_SCRIPTS: upload,
      SPRITE_CDP_TOKEN: 'c'.repeat(64) },
    stdio: ['ignore', 'pipe', 'inherit'] });
  t.after(() => spawner.kill('SIGKILL'));
  await new Promise((resolve, reject) => {
    let out = '';
    spawner.stdout.on('data', data => { out += data; if (/spawner listening/.test(out)) resolve(); });
    spawner.once('exit', code => reject(new Error(`the spawner exited ${code}`)));
  });
  const ask = args => new Promise(resolve => {
    const connection = connect(socket);
    let said = '';
    connection.on('data', data => { said += data; });
    connection.on('close', () => resolve(said));
    connection.on('error', () => {});
    connection.write(`AGENT-COMMAND\n${JSON.stringify({ command: 'node', args: [upload, ...args], env: { AGENT_UPLOAD: '{}' } })}\n`);
  });

  for (const args of [['--shared', '/etc'], ['--shared=/etc'], ['extra']]) {
    assert.equal(await ask(args), '', `refused, unanswered: ${args.join(' ')}`);
  }
  const ran = await ask([]);
  assert.deepEqual(JSON.parse(ran.split('\n')[0]), ['--shared', shared], ran);
  assert.match(ran, /"method":"agent\/exit","params":\{"code":0/);
});
