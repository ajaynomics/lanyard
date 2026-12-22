// agent/guest/entrypoint.sh starts sprite-relay.mjs only with a relay secret, and a relay that
// exits never takes the screen down with it (so the relay said "SPRITE_RELAY_SECRET is not set", exited, and the entrypoint stopped Xvfb, websockify, Chromium and the desk server). The real entrypoint runs only as root
// inside the image (docs/agent.md), so its own supervisor (from `PIDS=""` to the first spawn,
// and from after the desk server's spawn to its end) runs here, in bash, whose `jobs -l` reads
// as BusyBox's does (dash's does not), around stand-in programs.
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawn, spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

const AGENT = join(dirname(fileURLToPath(import.meta.url)), '..');
const ENTRYPOINT = readFileSync(join(AGENT, 'guest', 'entrypoint.sh'), 'utf8');
const RELAY = join(AGENT, 'sprite-relay.mjs');

const SECRET_LINE = 'RELAY_SECRET="${SPRITE_RELAY_SECRET:-}"';
const supervisor = ENTRYPOINT.match(/^PIDS=""\n[^]*?(?=^spawn xvfb )/m)?.[0];
const rest = ENTRYPOINT.match(/^spawn desk as_desk node "\$GUEST\/server\.js"\n([^]*)$/m)?.[1];

const alive = pid => { try { process.kill(pid, 0); return true; } catch { return false; } };

// The supervisor, with the desk server a long sleep (or `desk`) and the relay `relay`, each
// writing a line to its own file when it starts. Resolves its stdout, stderr and exit.
async function boot(t, { secret, relay = 'exec sleep 1000', desk = 'exec sleep 1000' }) {
  const dir = await privateDir('entrypoint-relay-');
  const script = [
    'set -eu',
    `LOGDIR=${dir}`, 'GUEST=/opt/agent', 'export LOGDIR',
    SECRET_LINE,
    `as_desk() { exec sh -c 'echo up >> "$LOGDIR/desk.starts"; ${desk}'; }`,
    `as_relay() { exec sh -c 'echo up >> "$LOGDIR/relay.starts"; ${relay}'; }`,
    supervisor,
    'spawn desk as_desk node "$GUEST/server.js"',
    rest
  ].join('\n');
  const env = { PATH: process.env.PATH, ...(secret ? { SPRITE_RELAY_SECRET: secret } : {}) };
  const child = spawn('bash', ['-c', script], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  let stdout = '', stderr = '';
  child.stdout.on('data', data => { stdout += data; });
  child.stderr.on('data', data => { stderr += data; });
  const exited = new Promise(resolve => child.on('exit', (code, signal) => resolve(code ?? signal)));
  t.after(() => { if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL'); });
  const started = await waitFor(() => stdout.match(/^started:([ 0-9]*)$/m)?.[1].trim().split(/ +/).map(Number), 5000,
    () => `the supervisor never said started: ${stderr}`, 25);
  const starts = name => readFile(join(dir, `${name}.starts`), 'utf8').then(text => text.split('\n').filter(Boolean).length, () => 0);
  return { child, exited, started, starts, said: () => stderr };
}

test('the supervisor is found in agent/guest/entrypoint.sh', () => {
  assert.ok(ENTRYPOINT.includes(`\n${SECRET_LINE}\n`), 'the relay secret is no longer read as the test reads it');
  assert.ok(supervisor && rest, 'the scan has stopped seeing the entrypoint\'s supervisor');
});

test('with no relay secret and no platform said, the relay never starts and the screen stays up', async t => {
  const guest = await boot(t, {});
  assert.equal(guest.started.length, 1, `only the desk server: ${guest.started}`);
  assert.equal(await guest.starts('relay'), 0);
  const [desk] = guest.started;
  assert.ok(alive(desk));
  guest.child.kill('SIGTERM');
  assert.equal(await guest.exited, 143, guest.said());
  assert.ok(!alive(desk), 'stopped with the entrypoint');
});

test('with a relay secret the relay starts, and one that exits is started again with the screen left up', async t => {
  const guest = await boot(t, { secret: 'a'.repeat(64), relay: 'exit 1' });
  assert.equal(guest.started.length, 2, 'the desk server and the relay');
  await waitFor(async () => await guest.starts('relay') >= 2, 5000, () => `the relay was not started again: ${guest.said()}`, 25);
  assert.equal(guest.child.exitCode, null, guest.said());
  assert.ok(alive(guest.started[0]), 'the desk server is still up');
  assert.equal(await guest.starts('desk'), 1, 'never restarted');
  assert.match(guest.said(), /entrypoint: the relay exited; starting it again/);
  guest.child.kill('SIGTERM');
  assert.equal(await guest.exited, 143, guest.said());
  assert.ok(!alive(guest.started[0]));
});

test('a relay that stays up is stopped with the rest', async t => {
  const guest = await boot(t, { secret: 'a'.repeat(64) });
  const [desk, relay] = guest.started;
  assert.ok(alive(desk) && alive(relay));
  guest.child.kill('SIGTERM');
  assert.equal(await guest.exited, 143, guest.said());
  assert.ok(!alive(desk) && !alive(relay));
});

test('any other child that exits still ends the boot, for the platform to start it again', async t => {
  const guest = await boot(t, { desk: 'exit 3' });
  assert.equal(await waitFor(guest.exited, 5000, 'the entrypoint did not end'), 1);
  assert.match(guest.said(), /child [0-9]+ exited; shutting down/);
});

// On a Sprite the relay still refuses to start without its secret, loudly.
test('the relay itself still exits loudly without its secret', () => {
  const ran = spawnSync(process.execPath, [RELAY, '--allow-root'], { env: { PATH: process.env.PATH, PORT: '0' }, encoding: 'utf8', timeout: 10000 });
  assert.deepEqual([ran.status, ran.stderr], [1, 'sprite-relay: SPRITE_RELAY_SECRET is not set\n']);
});
