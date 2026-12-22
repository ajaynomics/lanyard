// Run inside a disposable, network-isolated computer image, not on a host.
// The actual entrypoint starts all its normal services and a real Chromium.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdir, readdir, readFile, readlink } from 'node:fs/promises';
import { createServer } from 'node:http';
import { setTimeout as pause } from 'node:timers/promises';
import test from 'node:test';

const profile = '/home/browser/.config/chromium';
const pids = async () => (await readdir('/proc')).filter(name => /^\d+$/.test(name)).map(Number);

async function eventually(check, duration) {
  const end = performance.now() + duration;
  while (performance.now() < end) {
    const value = await check();
    if (value) return value;
    await pause(50);
  }
  throw new Error(`condition not met in ${duration} ms`);
}

test('actual guest entrypoint stops its browser, reaps the guest and reopens the same profile', { timeout: 55_000 }, async t => {
  assert.deepEqual(await readdir('/sys/class/net'), ['lo'], 'requires a loopback-only disposable guest');
  assert.match((await readFile('/proc/1/comm', 'utf8')).trim(), /^(docker-init|tini)$/, 'requires a disposable guest with a reaping init');
  assert.equal(process.getuid(), 0);
  await assert.rejects(readFile(`${profile}/Default/Preferences`), { code: 'ENOENT' });
  await mkdir('/tmp/proof', { recursive: true });
  const site = createServer((_, res) => res.end('<!doctype html><title>Shutdown proof</title>'));
  site.listen(0, '127.0.0.1');
  await once(site, 'listening');
  t.after(() => site.close());
  const url = `http://127.0.0.1:${site.address().port}/`;
  const initialPids = await pids();

  async function boot() {
    let logs = '';
    const guest = spawn('/bin/sh', ['/opt/agent/entrypoint.sh'], {
      env: { PATH: '/usr/bin:/bin', HOME: '/tmp/proof', TMPDIR: '/tmp/proof', SPRITE_RELAY_SECRET: 'a'.repeat(64) },
      stdio: ['ignore', 'pipe', 'pipe']
    });
    const exit = once(guest, 'exit');
    t.after(() => { if (guest.exitCode === null && guest.signalCode === null) guest.kill('SIGTERM'); });
    for (const stream of [guest.stdout, guest.stderr]) stream.on('data', chunk => { logs += chunk; });
    try {
      // Wait until the entrypoint owns every service, then until Chrome answers CDP.
      await eventually(() => logs.includes('started:'), 8_000);
      const token = (await readFile('/run/browser/cdp-token', 'utf8')).trim();
      const base = `http://127.0.0.1:9222/${token}`;
      const response = await eventually(async () => {
        const r = await fetch(`${base}/json/version`, { signal: AbortSignal.timeout(500) }).catch(() => null);
        return r?.ok && r;
      }, 12_000);
      assert.match((await response.json()).Browser, /Chrom(e|ium)\//);
      return { guest, exit, base, logs: () => logs };
    } catch (error) {
      error.message += `\nentrypoint output:\n${logs}\nChromium log:\n${await readFile('/run/sprite-logs/chromium.log', 'utf8').catch(() => '')}`;
      throw error;
    }
  }

  async function evaluate(base, expression) {
    const tab = await fetch(`${base}/json/new?${encodeURIComponent(url)}`, { method: 'PUT', signal: AbortSignal.timeout(5000) });
    assert.equal(tab.status, 200);
    const socket = new WebSocket((await tab.json()).webSocketDebuggerUrl);
    const limit = AbortSignal.timeout(5000);
    try {
      await once(socket, 'open', { signal: limit });
      return await eventually(async () => {
        const reply = once(socket, 'message', { signal: limit });
        socket.send(JSON.stringify({ id: 1, method: 'Runtime.evaluate', params: {
          expression: `location.href === ${JSON.stringify(url)} && (${expression})`, returnByValue: true
        } }));
        const [event] = await reply;
        return JSON.parse(event.data).result?.result?.value;
      }, 5000);
    } finally {
      socket.close();
    }
  }

  async function stop({ guest, exit, logs }) {
    const started = performance.now();
    assert.equal(guest.kill('SIGTERM'), true);
    const deadline = AbortSignal.timeout(17_000);
    const status = await Promise.race([exit, once(deadline, 'abort').then(() => null)]);
    const elapsed = Math.round(performance.now() - started);
    const cdpLog = await readFile('/run/sprite-logs/chromium.log', 'utf8');
    assert.deepEqual(status, [143, null], `entrypoint did not stop cleanly in 17s:\n${logs()}\n${cdpLog}`);
    t.diagnostic(`entrypoint exited in ${elapsed} ms`);
    // The entrypoint is not PID 1 for this check: exiting cannot make the
    // namespace disappear and hide an orphan. Its init reaps adopted zombies.
    await eventually(async () => (await pids()).every(pid => initialPids.includes(pid)), 1000);
    for (const lock of ['SingletonLock', 'SingletonSocket', 'SingletonCookie'])
      await assert.rejects(readlink(`${profile}/${lock}`), { code: 'ENOENT' }, `${lock} was left behind`);
    const { profile: saved } = JSON.parse(await readFile(`${profile}/Default/Preferences`, 'utf8'));
    assert.equal(saved.exit_type, 'Normal');
    assert.ok(elapsed < 6000, `ordinary stop spent ${elapsed} ms waiting for cleanup`);
    assert.doesNotMatch(logs() + cdpLog, /sending (TERM|KILL)/, 'ordinary stop must not escalate');
  }

  const first = await boot();
  assert.equal(await evaluate(first.base, 'localStorage.setItem("shutdown-proof", "kept"), localStorage.getItem("shutdown-proof")'), 'kept');
  await stop(first);
  const second = await boot();
  assert.equal(await evaluate(second.base, 'localStorage.getItem("shutdown-proof")'), 'kept');
  await stop(second);
});
