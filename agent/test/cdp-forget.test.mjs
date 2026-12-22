// Forgetting the screen's browser (agent/guest/forget.mjs, through cdp.mjs):
// Chromium stops, the profile it starts on goes, with its sign-ins and
// cookies, and Chromium starts again on a new one. Only that folder goes: a
// file beside it stays. Only a caller with DevTools' token can ask, and only
// with POST. Chromium here is a stand-in on the real pipe (pipe-chromium.mjs).
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFile, execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { listenCdpPort, privateDir, spawnGroup } from './processes.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const GUEST = join(HERE, '..', 'guest');
const TOKEN = 'b'.repeat(64);
const run = promisify(execFile);

// Its output, line by line, waited on: cdp.mjs says when its browser answered, the stand-in when it starts.
// A line not said within 10 s fails the test, saying which, rather than holding it.
function lines(stream) {
  let text = '';
  const waiting = [];
  const has = (line, count) => text.split(line).length - 1 >= count;
  stream.setEncoding('utf8').on('data', chunk => {
    text += chunk;
    for (const each of [...waiting]) if (has(each.line, each.count)) { waiting.splice(waiting.indexOf(each), 1); each.resolve(); }
  });
  const heard = (line, count = 1) => has(line, count) ? Promise.resolve() : new Promise((resolve, reject) => {
    const each = { line, count, resolve: () => { clearTimeout(each.timer); resolve(); } };
    each.timer = setTimeout(() => { waiting.splice(waiting.indexOf(each), 1); reject(new Error(`not said ${count} time(s) in 10 s: ${line}\n${text.slice(-2000)}`)); }, 10000);
    waiting.push(each);
  });
  return { said: () => text, heard };
}

test('forget stops the browser, deletes only the profile it starts on, and starts it again on a new one', async t => {
  // cdp.mjs refuses root, as a Sprite never runs it so; as root (CI), it runs as nobody.
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-cdp-forget-')) : await privateDir('omakase-cdp-forget-');
  if (root) t.after(() => rm(dir, { recursive: true, force: true }));
  const home = join(dir, 'home'), config = join(dir, 'config'), profile = join(config, 'chromium'), beside = join(config, 'beside.txt');
  await mkdir(home);
  await mkdir(join(profile, 'Default'), { recursive: true });
  await writeFile(join(profile, 'Default', 'Cookies'), 'signed-in.example.test session');
  await writeFile(beside, 'stays');
  await writeFile(join(home, 'boot'), '');
  const chromium = join(dir, 'chromium');
  await writeFile(chromium, `#!/bin/sh\nexec '${process.execPath}' '${join(HERE, 'pipe-chromium.mjs')}' "$@"\n`, { mode: 0o755 });
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const user = root ? { uid: 65534, gid: 65534 } : {};
  const cdp = spawnGroup(t, process.execPath, [join(GUEST, 'cdp.mjs'), '--port', '0', '--chromium', chromium, '--restart-ms', '50'], { ...user,
    env: { PATH: '/usr/bin:/bin', HOME: home, SPRITE_CDP_TOKEN: TOKEN, PI_DESKTOP_PROFILE_DIR: profile }, stdio: ['ignore', 'pipe', 'pipe'] });
  const out = lines(cdp.stdout), err = lines(cdp.stderr);
  const port = await listenCdpPort(cdp);
  await out.heard('cdp: the browser answered');
  const ask = async (path, method) => {
    const response = await fetch(`http://127.0.0.1:${port}${path}`, { method, signal: AbortSignal.timeout(5000) });
    return [response.status, await response.text()];
  };

  // Without the token, or without POST, nothing goes.
  assert.deepEqual(await ask('/forget', 'POST'), [404, 'Not found']);
  assert.deepEqual(await ask(`/${TOKEN}/forget`, 'GET'), [404, 'Not found']);
  assert.equal(await readFile(join(profile, 'Default', 'Cookies'), 'utf8'), 'signed-in.example.test session');

  const forget = token => run(process.execPath, [join(GUEST, 'forget.mjs')], { ...user, timeout: 10000,
    env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: `http://127.0.0.1:${port}/${token}` } });
  // Refused (here, the wrong token), forget.mjs says so and exits 1.
  const refused = await forget('c'.repeat(64)).then(() => assert.fail('forget.mjs exited 0 when refused'), error => error);
  assert.equal(refused.code, 1);
  assert.deepEqual(JSON.parse(refused.stdout), { ok: false, error: "The screen's browser did not forget: 404 Not found" });
  assert.equal(await readFile(join(profile, 'Default', 'Cookies'), 'utf8'), 'signed-in.example.test session');

  const { stdout } = await forget(TOKEN);
  assert.deepEqual(JSON.parse(stdout), { ok: true });
  assert.equal(existsSync(join(profile, 'Default', 'Cookies')), false, 'the profile and its cookies are gone');
  assert.equal(await readFile(beside, 'utf8'), 'stays', 'a file beside the profile is untouched');
  await err.heard('pipe-chromium: started', 2);
  await out.heard('cdp: the browser answered', 2);
  assert.equal((await ask(`/${TOKEN}/json/version`, 'GET'))[0], 200, out.said());
});

test('the browser spawner may run forget.mjs', async () => {
  const entrypoint = await readFile(join(GUEST, 'entrypoint.sh'), 'utf8');
  assert.match(entrypoint.match(/^SCRIPTS=(.*)$/m)?.[1] ?? '', /(^|:)\$GUEST\/forget\.mjs(:|$)/);
});
