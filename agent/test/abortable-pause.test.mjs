// A pause between retries ends when the call it belongs to is stopped (agent/pause.mjs). A plain timer held a
// Cancel for the whole pause: up to 15 seconds for a computer's wake, 1, 2 and 4 for a Rails call.
import assert from 'node:assert/strict';
import test from 'node:test';
import { abortablePause } from '../pause.mjs';

test('a pause ends as soon as its signal aborts, and resolves, leaving the caller to say why', async () => {
  const controller = new AbortController();
  const started = Date.now();
  setTimeout(() => controller.abort(), 20);
  assert.equal(await abortablePause(15_000, controller.signal), undefined);
  assert.ok(Date.now() - started < 500, `waited ${Date.now() - started} ms`);
});

test('a pause whose signal already aborted does not wait; one with no signal waits its time', async () => {
  let started = Date.now();
  await abortablePause(15_000, AbortSignal.abort());
  assert.ok(Date.now() - started < 500, `waited ${Date.now() - started} ms`);

  started = Date.now();
  await abortablePause(60);
  assert.ok(Date.now() - started >= 50, `waited only ${Date.now() - started} ms`);
});
