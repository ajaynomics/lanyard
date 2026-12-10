// Which platform makes the microVM computers is a setting, as Active Job's
// queue adapter is: COMPUTER_ADAPTER names agent/<adapter>-bridge.mjs, the
// command-line bridge every wake, state, destroy, screen and browser call
// runs. Unset, it is sprites, as before. A name with no bridge stops the
// sidecar at start, saying which, rather than failing at a person's first wake.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { computerBridge } from '../computers.mjs';

const AGENT = join(dirname(fileURLToPath(import.meta.url)), '..');

test('unset, the computers run through the Sprites bridge', () => {
  assert.equal(computerBridge(undefined), join(AGENT, 'sprites-bridge.mjs'));
  assert.equal(computerBridge(''), join(AGENT, 'sprites-bridge.mjs'));
});

test('COMPUTER_ADAPTER names the bridge', () => {
  assert.equal(computerBridge('sprites'), join(AGENT, 'sprites-bridge.mjs'));
});

test('an adapter with no bridge stops the start, naming it', () => {
  assert.throws(() => computerBridge('nowhere'), /computer_adapter_unknown: nowhere/);
});

test('an adapter name is a plain word, never a path', () => {
  for (const name of ['../sprites', 'sprites/../x', '/etc/passwd', 'Sprites', 'sprites.mjs']) {
    assert.throws(() => computerBridge(name), /computer_adapter_unknown/, name);
  }
});
