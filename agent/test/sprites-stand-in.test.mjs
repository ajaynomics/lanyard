// The Sprites stand-in answers a boot that fails as the platform does, 500
// start_failed, at once. Unanswered, the bridge waited out its boot bound
// (10 minutes) and the suite's 300 s timeout ended the test instead, with
// no word of why (#764 class).
import assert from 'node:assert/strict';
import test from 'node:test';
import { readdirSync, readFileSync } from 'node:fs';
import { connect } from 'node:net';
import { wakeSprite } from '../computers.mjs';
import { spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';

function spritesEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

// What the platform's connect says to a client asking to upgrade.
function upgrade(api, name) {
  return new Promise((resolve, reject) => {
    const { port } = new URL(api.url);
    const socket = connect(Number(port), '127.0.0.1', () => socket.write(`GET /v2/sprites/${name}/connect HTTP/1.1\r\nHost: stand-in\r\n` +
      `Authorization: Bearer ${api.token}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n`));
    let said = '';
    socket.on('data', data => { said += data; });
    socket.on('close', () => resolve(said));
    socket.on('error', reject);
  });
}

// The processes of this user still running with `home` as their HOME, as each
// of a sprite's spawners has. One gone, or another user's, is not.
function runningIn(home) {
  return readdirSync('/proc').filter(pid => /^\d+$/.test(pid)).filter(pid => {
    try {
      return readFileSync(`/proc/${pid}/environ`, 'utf8').split('\0').includes(`HOME=${home}`);
    } catch (error) {
      if (error.code === 'ENOENT' || error.code === 'EACCES' || error.code === 'ESRCH') return false;
      throw error;
    }
  });
}

test('a sprite whose boot fails is answered 500 start_failed at once, by its make and its connect, and leaves nothing running', { timeout: 30000 }, async t => {
  // Its browser's spawner refuses an argument it does not know and exits 1.
  const api = await spritesStandIn(await privateDir('omakase-start-failed-'), { browserEnv: {}, browserArgs: ['--not-an-argument'] });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(() => api.close());
  const name = 'sf-1';

  const asked = Date.now();
  await assert.rejects(wakeSprite(name), { message: /creating the sprite failed \(500 start_failed\): .*exited with code 1/ });
  assert.ok(Date.now() - asked < 10000, `answered in ${Date.now() - asked} ms`);

  const said = await upgrade(api, name);
  assert.match(said, /^HTTP\/1\.1 500 /, said);
  assert.match(said, /"code":"start_failed"/, said);
  assert.deepEqual(runningIn(api.homeOf(name)), [], 'the spawner that did start is stopped');
});
