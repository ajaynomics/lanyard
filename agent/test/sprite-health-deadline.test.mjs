// A woken Sprite has its boot limit (--boot-ms) for its relay to say it runs. Each health check waits only what is
// left of that limit (agent/sprites-bridge.mjs ensureRunning): one that hangs near the end used to wait a whole
// limit more, so the wake could take nearly twice it, then die of the check's own timeout.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const bridge = fileURLToPath(new URL('../sprites-bridge.mjs', import.meta.url));
// The platform, stood in: the Sprite runs; its relay says it isn't up twice, then a check hangs until its timeout.
const platform = `data:text/javascript,${encodeURIComponent(`
  let checks = 0;
  const json = body => new Response(JSON.stringify(body), { status: 200, headers: { 'Content-Type': 'application/json' } });
  globalThis.fetch = async (url, { signal } = {}) => {
    if (!String(url).endsWith('/health')) return json({ name: 'test-health-deadline', state: 'running', ip: '10.0.0.1' });
    if (++checks < 3) return json({ entrypoint: 'none' });
    // A real hung socket keeps the process alive; AbortSignal.timeout's timer alone does not, so this one does.
    const alive = setInterval(() => {}, 1000);
    return new Promise((_, reject) => signal.addEventListener('abort', () => { clearInterval(alive); reject(signal.reason); }, { once: true }));
  };`)}`;

test('a relay that never says it runs ends the wake at its boot limit, in its own words', () => {
  const started = Date.now();
  const run = spawnSync(process.execPath, ['--import', platform, bridge, 'test-health-deadline', 'wake', '--boot-ms', '3000'], {
    env: { SPRITES_URL: 'http://127.0.0.1:9', SPRITES_TOKEN: 'fictional', SPRITES_IMAGE: 'fictional' },
    encoding: 'utf8', timeout: 15_000
  });
  const took = Date.now() - started;

  assert.notEqual(run.status, 0, run.stdout);
  assert.match(run.stderr, /the sprite did not start its relay in time/);
  // The third check starts about 2 s in; it may wait only the second left, not another 3.
  assert.ok(took < 4_500, `took ${took} ms against a 3000 ms boot limit`);
});
