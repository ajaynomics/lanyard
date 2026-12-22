import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { eventually, listenCdpPort, privateDir, spawnGroup } from './processes.mjs';

const token = 'c'.repeat(64);

// On SIGTERM (the entrypoint stopping the guest), cdp.mjs asks its Chromium to
// close over the DevTools pipe and waits for it to exit, so the profile is
// saved, before it exits itself; only a Chromium that will not close gets TERM,
// then KILL. Rebuilds #760.

// An owned child with real fd 3/4 pipes and signal delivery. The slow one
// acknowledges Browser.close before exiting; the stubborn one never does.
const browserFixture = String.raw`
const fs = require('node:fs');
const { Socket } = require('node:net');
const path = require('node:path');
const trace = path.join(process.env.HOME, 'trace');
const record = line => fs.appendFileSync(trace, line + '\n');
const stubborn = fs.existsSync(path.join(process.env.HOME, 'stubborn'));
process.on('SIGTERM', () => record('term'));
record('start ' + process.pid);
const pipe = new Socket({ fd: 3, readable: true, writable: false });
let buffer = '';
pipe.setEncoding('utf8');
pipe.on('data', chunk => {
  buffer += chunk;
  for (let end; (end = buffer.indexOf('\0')) !== -1;) {
    const { id, method } = JSON.parse(buffer.slice(0, end));
    buffer = buffer.slice(end + 1);
    if (method === 'Browser.getVersion') fs.writeSync(4, JSON.stringify({ id, result: { product: 'Fixture' } }) + '\0');
    if (method === 'Browser.close') {
      record('close');
      if (!stubborn) {
        fs.writeSync(4, JSON.stringify({ id, result: {} }) + '\0');
        setTimeout(() => { record('exited cleanly'); process.exit(0); }, 1300);
      }
    }
  }
});
setTimeout(() => process.exit(2), 16_000);
`;

async function run(t, stubborn) {
  // As cdp.test.mjs: as root the supervisor runs as nobody, who cannot enter the private parent.
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-cdp-shutdown-')) : await privateDir('omakase-cdp-shutdown-');
  if (root) t.after(() => rm(dir, { recursive: true, force: true }));
  const fixture = join(dir, 'browser.cjs');
  const launcher = join(dir, 'browser');
  await writeFile(fixture, browserFixture);
  await writeFile(launcher, `#!/bin/sh\nexec "${process.execPath}" "${fixture}"\n`, { mode: 0o755 });
  if (stubborn) await writeFile(join(dir, 'stubborn'), '');
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const parent = spawnGroup(t, process.execPath, [new URL('../guest/cdp.mjs', import.meta.url).pathname, '--port', '0', '--chromium', launcher], {
    ...(root ? { uid: 65534, gid: 65534 } : {}),
    env: { PATH: '/usr/bin:/bin', HOME: dir, SPRITE_CDP_TOKEN: token, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') },
    stdio: ['ignore', 'pipe', 'inherit']
  });
  // Bound by cdp.mjs itself (port 0) and read back, never a port closed here and taken again.
  const port = await listenCdpPort(parent);
  parent.stdout.resume();
  const exit = once(parent, 'exit', { signal: AbortSignal.timeout(16_000) });
  await eventually(async () => {
    const response = await fetch(`http://127.0.0.1:${port}/${token}/json/version`, { signal: AbortSignal.timeout(500) }).catch(() => null);
    return response?.ok && (await response.json()).Browser === 'Fixture';
  });
  const trace = async () => (await readFile(join(dir, 'trace'), 'utf8')).trim().split('\n');
  const [start] = await trace();
  const pid = Number(/^start (\d+)$/.exec(start)[1]);
  const signalled = performance.now();
  assert.equal(parent.kill('SIGTERM'), true);
  const status = await exit;
  const elapsed = performance.now() - signalled;
  const records = (await trace()).slice(1);
  t.diagnostic(`supervisor exited in ${Math.round(elapsed)} ms; child trace: ${records.join(', ')}`);
  assert.deepEqual(records, stubborn ? ['close', 'term'] : ['close', 'exited cleanly']);
  assert.deepEqual(status, [0, null]);
  assert.ok(elapsed >= (stubborn ? 9000 : 1250) && elapsed < (stubborn ? 12_000 : 5000), `unexpected shutdown time: ${elapsed} ms`);
  await assert.rejects(readFile(`/proc/${pid}/stat`), { code: 'ENOENT' });
}

test('SIGTERM waits for the CDP reply and the owned child, without sending it a signal', { timeout: 18_000 }, t => run(t, false));
test('only a stubborn owned child gets TERM then KILL, and is reaped within budget', { timeout: 18_000 }, t => run(t, true));
