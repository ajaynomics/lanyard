import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const bridge = fileURLToPath(new URL('../sprites-bridge.mjs', import.meta.url));
// Says how long the bridge's first platform request may take, its boot
// limit, and exits before anything is sent.
const said = `data:text/javascript,${encodeURIComponent(
  "AbortSignal.timeout = ms => { process.stdout.write(String(ms)); process.exit(0); };")}`;

const bootLimit = (args = [], env = {}) => {
  const run = spawnSync(process.execPath, ['--import', said, bridge, 'test-boot-limit', 'wake', ...args], {
    env: { SPRITES_URL: 'http://127.0.0.1:9', SPRITES_TOKEN: 'fictional', SPRITES_IMAGE: 'fictional', ...env },
    encoding: 'utf8', timeout: 10000
  });
  assert.equal(run.status, 0, run.stderr);
  return Number(run.stdout);
};

// A first Sprite pulls the agent image, which took 144 s once; the old
// two-minute limit gave up on it.
// Only a test shortens it, by --boot-ms; no setting in the environment does.
test('a sprite has ten minutes to boot unless a test says --boot-ms', () => {
  assert.equal(bootLimit(), 600000);
  assert.equal(bootLimit(['--boot-ms', '300']), 300);
  assert.equal(bootLimit([], { SPRITES_BOOT_MS: '300' }), 600000);
});
