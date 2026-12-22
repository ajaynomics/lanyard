import assert from 'node:assert/strict';
import test from 'node:test';
import { spawn } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { privateDir } from './processes.mjs';

// The Sprite's relay and spawner read what the network and the agent send, so
// neither runs as root. No setting in the environment lets
// one: only --allow-root, which the tests alone pass and agent/guest/entrypoint.sh
// never does. Each is started here as if root, whoever runs the tests.
const AGENT = join(dirname(fileURLToPath(import.meta.url)), '..');
const RELAY = join(AGENT, 'sprite-relay.mjs');
const SPAWNER = join(AGENT, 'guest', 'spawner.mjs');
const AS_ROOT = 'data:text/javascript,process.getuid=()=>0';

// What it said on stderr, and whether it got past the root check: it exited
// (code), or it said `ready` on stdout and was stopped.
function start(file, args, env, ready) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, ['--import', AS_ROOT, file, ...args], { env: { PATH: process.env.PATH, ...env }, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '', stderr = '';
    const timer = setTimeout(() => { child.kill('SIGKILL'); reject(new Error(`${file} neither exited nor listened: ${stderr}`)); }, 10000);
    child.stdout.on('data', data => { stdout += data; if (ready && ready.test(stdout)) child.kill('SIGKILL'); });
    child.stderr.on('data', data => { stderr += data; });
    child.on('exit', code => { clearTimeout(timer); resolve({ code, stderr, listened: Boolean(ready?.test(stdout)) }); });
  });
}

const relayEnv = { SPRITE_RELAY_SECRET: 'x'.repeat(32), PORT: '0' };

test('SPRITE_TEST_AS_ROOT no longer lets the relay or the spawner run as root', async () => {
  const relay = await start(RELAY, [], { ...relayEnv, SPRITE_TEST_AS_ROOT: '1' }, /listening/);
  assert.match(relay.stderr, /sprite-relay: refusing to run as root/);
  assert.equal(relay.code, 1);

  const dir = await privateDir('root-refusal-');
  const spawner = await start(SPAWNER, [], { HOME: dir, SPRITE_SPAWN_SOCKET: join(dir, 'agent.sock'), SPRITE_TEST_AS_ROOT: '1' }, /spawner listening/);
  assert.match(spawner.stderr, /spawner: refusing to run as root/);
  assert.equal(spawner.code, 1);
});

test('--allow-root lets the tests run them as root', async () => {
  const relay = await start(RELAY, ['--allow-root'], relayEnv, /listening/);
  assert.doesNotMatch(relay.stderr, /refusing to run as root/);
  assert.ok(relay.listened, `the relay listened: ${relay.stderr}`);

  const dir = await privateDir('root-refusal-');
  const spawner = await start(SPAWNER, ['--allow-root'], { HOME: dir, SPRITE_SPAWN_SOCKET: join(dir, 'agent.sock') }, /spawner listening/);
  assert.doesNotMatch(spawner.stderr, /refusing to run as root/);
  assert.ok(spawner.listened, `the spawner listened: ${spawner.stderr}`);
});

// A typo, or anything unknown beside the flag, is refused, not ignored.
test('any other argument is refused', async () => {
  const dir = await privateDir('root-refusal-');
  for (const args of [['--allow-roots'], ['--allow-root', 'extra']]) {
    const relay = await start(RELAY, args, relayEnv, /listening/);
    assert.equal(relay.code, 1, `relay ${args.join(' ')}`);
    assert.match(relay.stderr, /sprite-relay: unknown argument/);
    assert.ok(!relay.listened);

    const spawner = await start(SPAWNER, args, { HOME: dir, SPRITE_SPAWN_SOCKET: join(dir, 'agent.sock') }, /spawner listening/);
    assert.equal(spawner.code, 1, `spawner ${args.join(' ')}`);
    assert.match(spawner.stderr, /spawner: unknown argument/);
    assert.ok(!spawner.listened);
  }
});
