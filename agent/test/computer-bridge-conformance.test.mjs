// What every computer bridge answers (agent/computers.mjs runs them): the
// command-line contract, run against each bridge with its platform faked on
// loopback. A new platform is one more entry in PLATFORMS, and passes this
// unchanged before computers.mjs may use it.
//
//   <machine> wake    exit 0; prints `woke` first when it was not running,
//                     then at most its image, on lines of their own
//   <machine> state   exit 0; prints `missing`, `running` or the platform's
//                     word for a sleeping one, then at most its image
//   <machine> destroy exit 0, gone already included
//   anything else, or a name that is not one, exit 1 with the bridge's own
//   name first on stderr
import assert from 'node:assert/strict';
import test from 'node:test';
import { join, dirname } from 'node:path';
import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { spritesStandIn } from './sprites-stand-in.mjs';
import { boxdStandIn } from './boxd-stand-in.mjs';
import { privateDir } from './processes.mjs';

const AGENT = join(dirname(fileURLToPath(import.meta.url)), '..');

// Each platform, faked: `env` is what its bridge reads, `sleep(name)` puts one to sleep as the platform would.
const PLATFORMS = {
  sprites: async root => {
    const api = await spritesStandIn(root);
    return { env: { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image }, sleep: name => api.stop(name), close: () => api.close() };
  },
  // boxd hibernates a machine idle past its own time.
  boxd: async () => {
    const api = await boxdStandIn();
    return { env: { BOXD_BASE_URL: api.url, BOXD_API_KEY: api.token, SPRITES_IMAGE: api.image }, sleep: name => api.hibernate(name), close: () => api.close() };
  }
};

const run = (platform, env, args) => new Promise(resolve => execFile(process.execPath, [join(AGENT, `${platform}-bridge.mjs`), ...args],
  { env: { PATH: process.env.PATH, ...env } },
  (error, stdout, stderr) => resolve({ code: error?.code ?? 0, lines: stdout.split('\n').filter(Boolean), stderr })));

for (const [platform, fake] of Object.entries(PLATFORMS)) {
  test(`the ${platform} bridge answers the computer bridge contract`, async t => {
    const faked = await fake(await privateDir(`bridge-${platform}-`));
    t.after(() => faked.close());
    const bridge = (...args) => run(platform, faked.env, args);
    const state = async name => (await bridge(name, 'state')).lines[0];

    assert.equal(await state('cb-one'), 'missing');

    const made = await bridge('cb-one', 'wake');
    assert.equal(made.code, 0, made.stderr);
    assert.equal(made.lines[0], 'woke', 'one it made was not running before');
    assert.ok(made.lines.length <= 2, `woke, then at most its image: ${made.lines}`);
    assert.equal(await state('cb-one'), 'running');

    const again = await bridge('cb-one', 'wake');
    assert.equal(again.code, 0, again.stderr);
    assert.notEqual(again.lines[0], 'woke', 'one already running is not woken');

    await faked.sleep('cb-one');
    assert.notEqual(await state('cb-one'), 'running');
    assert.equal((await bridge('cb-one', 'wake')).lines[0], 'woke', 'a sleeping one is woken');

    assert.equal((await bridge('cb-one', 'destroy')).code, 0);
    assert.equal(await state('cb-one'), 'missing');
    assert.equal((await bridge('cb-one', 'destroy')).code, 0, 'gone already is fine');

    for (const args of [['cb-one', 'fly'], ['Not A Name', 'state'], ['cb-one']]) {
      const refused = await bridge(...args);
      assert.equal(refused.code, 1, args.join(' '));
      assert.match(refused.stderr, new RegExp(`^${platform}-bridge: `), args.join(' '));
    }
  });
}

// Its screen and desktop are offered (agent/test/boxd-bridge.test.mjs); a command connector not yet.
test('a boxd machine offers no command connector, and says so', async t => {
  const faked = await PLATFORMS.boxd();
  t.after(() => faked.close());
  for (const mode of ['command']) {
    const refused = await run('boxd', faked.env, ['cb-two', mode]);
    assert.equal(refused.code, 1, mode);
    assert.equal(refused.stderr, `boxd-bridge: ${mode} is not offered on boxd yet\n`, mode);
  }
});

// screen and desk are no longer turned away as not offered: both reach the platform.
test('a boxd machine\'s screen and desktop are offered', async t => {
  const faked = await PLATFORMS.boxd();
  t.after(() => faked.close());
  for (const mode of ['screen', 'desk']) {
    const tried = await run('boxd', faked.env, ['cb-three', mode, '--existing']);
    assert.equal(tried.code, 1, mode);
    assert.equal(tried.stderr, 'boxd-bridge: cb-three does not exist\n', `${mode} asked boxd for the machine`);
  }
});
