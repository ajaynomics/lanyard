import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { test } from 'node:test';
import { buildHandler } from '../guest/server.js';

// A Sprite just woken from sleep takes its first screenshot before Chromium has
// shown a window, which came out grey. The desktop waits for a visible window,
// polling, before it captures; when none comes it captures anyway and says so.
async function desk(t, windows) {
  const seen = [];
  let polls = 0;
  const backend = {
    geometry: async () => '1280 800',
    run: async () => ({ stdout: '', stderr: '' }),
    browserWindow: async () => { polls += 1; seen.push(`poll ${polls}`); return windows(polls); },
    capture: async () => { seen.push('capture'); return { png: Buffer.from('png'), width: 1280, height: 800, mime: 'image/png' }; }
  };
  const server = createServer(buildHandler({ token: 't', backend, windowPollMs: 10, windowWaitMs: 200 }));
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => server.close());
  const response = await fetch(`http://127.0.0.1:${server.address().port}/action`, {
    method: 'POST', headers: { Authorization: 'Bearer t', 'Content-Type': 'application/json' }, body: JSON.stringify({ action: 'screenshot' }) });
  return { reply: await response.json(), seen, polls: () => polls };
}

test('the first screenshot waits until Chromium shows a window', async t => {
  const { reply, seen } = await desk(t, polls => polls >= 3);
  assert.equal(reply.ok, true);
  assert.deepEqual(seen, ['poll 1', 'poll 2', 'poll 3', 'capture']);
  assert.equal(reply.result, 'captured');
});

test('with no window in time, the screenshot is taken anyway and says the browser is still starting', async t => {
  const { reply, seen, polls } = await desk(t, () => false);
  assert.equal(reply.ok, true);
  assert.equal(seen.at(-1), 'capture');
  assert.ok(polls() >= 10, `polled ${polls()} times`);
  assert.match(reply.result, /the browser is still starting/);
});
