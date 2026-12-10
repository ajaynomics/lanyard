import assert from 'node:assert/strict';
import test from 'node:test';
import { BRIDGE_CRASH_SKIP, quarantinedBridgeCrash } from './quarantine.mjs';

// What a test's context records of a skip.
function context() {
  const skipped = [];
  return { skipped, skip: message => skipped.push(message) };
}

test('a crashed bridge child\'s footer alone skips the test, saying why', async () => {
  const t = context();
  await quarantinedBridgeCrash(t, async () => { throw new Error('Node.js v24.22.1'); });
  assert.deepEqual(t.skipped, [ BRIDGE_CRASH_SKIP ]);
});

test('any other failure still fails, the footer inside other words included, and nothing is skipped', async () => {
  for (const message of [ 'sprite_unavailable', 'Expected values to be strictly equal', 'crashed: Node.js v24.22.1', 'Node.js v24' ]) {
    const t = context();
    await assert.rejects(quarantinedBridgeCrash(t, async () => { throw new Error(message); }), { message });
    assert.deepEqual(t.skipped, [], message);
  }
});

test('a test that passes runs whole and skips nothing', async () => {
  const t = context();
  assert.equal(await quarantinedBridgeCrash(t, async () => 'done'), 'done');
  assert.deepEqual(t.skipped, []);
});
