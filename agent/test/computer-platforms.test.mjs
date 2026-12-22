// Which platform makes an agent's microVM is the agent's own, from its
// Computer record in Rails, never one setting for every agent: a Sprite stays
// a Sprite, and a boxd machine runs through boxd's bridge. The sidecar offers
// each platform it has a credential for.
import assert from 'node:assert/strict';
import test from 'node:test';
import { symlink } from 'node:fs/promises';
import { join, dirname } from 'node:path';
import { localDaemon } from '@earendil-works/pi-env';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import * as computers from '../computers.mjs';
import { boxdStandIn } from './boxd-stand-in.mjs';
import { privateDir } from './processes.mjs';

const { validComputer, offeredComputers, computerBridge, spritesComputers } = computers;
const image = 'registry.example/agent:1';

test('a boxd machine is described as a Sprite is', () => {
  const size = { cpus: 2, memoryMib: 4096, diskMib: 8192 };
  assert.deepEqual(validComputer({ provider: 'boxd', name: 'ss-b6' }), { provider: 'boxd', name: 'ss-b6' });
  assert.deepEqual(validComputer({ provider: 'boxd', name: 'ss-b6', size, notesFile: true, keepImage: true, idleStop: true }),
    { provider: 'boxd', name: 'ss-b6', size, notesFile: true, keepImage: true, idleStop: true });
  assert.equal(validComputer({ provider: 'boxd', name: 'Not A Name' }), undefined);
  assert.equal(validComputer({ provider: 'boxd' }), undefined);
  assert.equal(validComputer({ provider: 'fly', name: 'ss-b6' }), undefined);
});

test('each platform is offered with its own credential and an image, and only that one', () => {
  const offered = env => {
    // As server.mjs reads them from the environment bin/agent passes.
    const sprites = env.SPRITES_TOKEN ? { token: env.SPRITES_TOKEN, image: env.SPRITES_IMAGE } : undefined;
    const offer = offeredComputers({ execution: 'none', sprites, boxd: computers.boxdSettings?.(env) });
    return { sprites: offer.sprites, boxd: offer.boxd };
  };
  assert.deepEqual(offered({ SPRITES_TOKEN: 'sprites-token', BOXD_API_KEY: 'boxd-key', SPRITES_IMAGE: image }), { sprites: true, boxd: true });
  assert.deepEqual(offered({ SPRITES_TOKEN: 'sprites-token', SPRITES_IMAGE: image }), { sprites: true, boxd: false });
  assert.deepEqual(offered({ BOXD_API_KEY: 'boxd-key', SPRITES_IMAGE: image }), { sprites: false, boxd: true });
  assert.deepEqual(offered({ SPRITES_TOKEN: 'sprites-token', BOXD_API_KEY: 'boxd-key' }), { sprites: false, boxd: false }, 'no image');
});

// No credential in this process, so each bridge stops before any network and names itself.
test('each platform\'s machines run through that platform\'s bridge', async () => {
  for (const platform of ['sprites', 'boxd']) {
    const machines = spritesComputers({ token: 'a-token', image, bridge: computerBridge(platform) });
    await assert.rejects(machines.destroy(`ss-${platform}-c1`), new RegExp(`${platform}-bridge`), platform);
    machines.close();
  }
});

test('a machine reached through boxd stays boxd\'s for every later call by name', async () => {
  const machines = spritesComputers({ token: 'a-token', image, bridge: computerBridge('boxd') });
  await assert.rejects(machines.destroy('ss-b9-c1'), /boxd-bridge/);
  await assert.rejects(computers.destroySprite('ss-b9-c1'), /boxd-bridge/, 'the module\'s own calls by name');
  machines.close();
});

test('a boxd connection does not pass --awake to boxd-bridge', async t => {
  const daemonDir = await privateDir('omakase-boxd-no-awake-daemon-');
  await symlink(localDaemon(), join(daemonDir, 'pi-env'));
  const api = await boxdStandIn({ machineEnv: { PATH: `${daemonDir}:${dirname(process.execPath)}:/usr/bin:/bin` } });
  const saved = { BOXD_BASE_URL: process.env.BOXD_BASE_URL, BOXD_API_KEY: process.env.BOXD_API_KEY, SPRITES_IMAGE: process.env.SPRITES_IMAGE };
  Object.assign(process.env, { BOXD_BASE_URL: api.url, BOXD_API_KEY: api.token, SPRITES_IMAGE: api.image });
  const logs = [];
  const machines = spritesComputers({ token: api.token, image: api.image, bridge: computerBridge('boxd'), onLog: text => logs.push(text) });
  t.after(async () => {
    machines.close();
    await api.close();
    for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value;
  });
  const env = await machines.env('ss-boxd-no-awake-c1');
  let output = '';
  const ran = await env.exec('pwd', { onOutput: text => { output += text; } }, ctx);
  assert.equal(ran.ok, true, logs.join(''));
  assert.equal(output.trim(), api.machines.get('ss-boxd-no-awake-c1').dir);
});
