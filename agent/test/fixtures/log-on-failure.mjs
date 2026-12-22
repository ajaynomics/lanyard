// Run by log-on-failure.test.mjs as its own `node --test`: two wakes whose
// bridge crashes at its start, each logging through logOnFailure. The first
// test then fails on purpose, so its bridge's lines are printed; the second
// passes, so its lines are not.
import assert from 'node:assert/strict';
import test from 'node:test';
import { wakeSprite } from '../../computers.mjs';
import { logOnFailure } from '../sprites-stand-in.mjs';

process.env.NODE_OPTIONS = `--import=data:text/javascript,${encodeURIComponent('throw new Error("boom at start")')}`;

test('a test that fails shows what its bridge said', async t => {
  await assert.rejects(wakeSprite('lf-shown', undefined, { onLog: logOnFailure(t) }));
  assert.fail('failing on purpose');
});

test('a test that passes keeps its bridge quiet', async t => {
  await assert.rejects(wakeSprite('lf-quiet', undefined, { onLog: logOnFailure(t) }));
});
