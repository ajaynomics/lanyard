// How open (relay-dial.mjs) treats a relay the platform's connect can't
// reach: a non-101 answer and a reset are retried every RETRY_MS until
// OPEN_MS, then RelayUnreachable; silence is RelayUnreachable at DIAL_MS,
// never retried. Time is Node's fake clock: the test moves it, and only once
// open is waiting on it, so no assertion rests on the wall clock.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { DIAL_MS, OPEN_MS, RETRY_MS, RelayUnreachable, open } from '../relay-dial.mjs';

const NAME = 'fictional-sprite';
// The runner's own timer, not the fake one: a test that would wait forever fails instead.
const WITHIN = { timeout: 10_000 };

// Every timer open sets, in order, with its delay. Each request the local
// platform sees notes how many had been set by then, so a timer set after it
// is known to be open's reaction to that answer.
const timers = [];
const turn = () => new Promise(resolve => setImmediate(resolve));

// A local platform whose connect answers each request with `answer`, noting
// the fake time of each.
async function platform(t, answer) {
  const seen = [];
  const note = request => seen.push({ at: Date.now(), path: request.url, upgrade: request.headers.upgrade, timersBefore: timers.length });
  const server = createServer((request, response) => { note(request); answer(request, response); });
  server.on('upgrade', (request, socket) => { note(request); answer(request, null, socket); });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => { server.closeAllConnections?.(); server.close(); });
  return { seen, base: `http://127.0.0.1:${server.address().port}` };
}

// Fake setTimeout and Date, noting each timer set.
function fakeClock(t) {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 1_000_000 });
  const fake = globalThis.setTimeout;
  timers.length = 0;
  globalThis.setTimeout = (callback, ms, ...rest) => { timers.push(ms); return fake(callback, ms, ...rest); };
  t.after(() => { globalThis.setTimeout = fake; });
  return ms => t.mock.timers.tick(ms);
}

const opened = (base) => open({ ip: '10.0.0.1', port: 8080 }, { name: NAME, platform: { base, token: 'fictional-token' } });

// Runs open to its end: after each answer, once open has set its RETRY_MS
// sleep, the clock moves RETRY_MS.
async function retriedUntilGivenUp(t, { seen, base }) {
  const tick = fakeClock(t);
  let settled = false;
  const opening = opened(base).finally(() => { settled = true; });
  opening.catch(() => {});
  for (let answered = 0; ; answered++) {
    while (!settled && seen.length <= answered) await turn();
    while (!settled && !timers.slice(seen[answered].timersBefore).includes(RETRY_MS)) await turn();
    if (settled) return opening;
    tick(RETRY_MS);
  }
}

const assertRetriedEveryRetryMs = seen => {
  assert.ok(seen.length > 2, `retried (${seen.length} tries)`);
  assert.ok(seen.every(({ path, upgrade }) => path === `/v2/sprites/${NAME}/connect` && upgrade === 'websocket'), 'each a connect upgrade');
  const gaps = seen.slice(1).map((entry, index) => entry.at - seen[index].at);
  assert.deepEqual([...new Set(gaps)], [RETRY_MS], 'every RETRY_MS, by the fake clock');
  assert.ok(seen.at(-1).at - seen[0].at >= OPEN_MS, 'until OPEN_MS had passed');
  assert.ok(seen.at(-1).at - seen[0].at <= OPEN_MS + RETRY_MS, 'and no longer');
};

test('the limits are what the bridge has always used', () => {
  assert.deepEqual([DIAL_MS, OPEN_MS, RETRY_MS], [5000, 30000, 500]);
});

test('a connect answered without 101 is retried every 500 ms, then RelayUnreachable at 30 s', WITHIN, async t => {
  const relay = await platform(t, (request, response, socket) =>
    socket.end('HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'));
  await assert.rejects(retriedUntilGivenUp(t, relay), error =>
    error instanceof RelayUnreachable && error.message === `${NAME}'s relay refused connections for 30 s (connecting through the platform failed (502))`);
  assertRetriedEveryRetryMs(relay.seen);
});

test('a connect reset (ECONNRESET) is retried the same way, then RelayUnreachable at 30 s', WITHIN, async t => {
  const relay = await platform(t, (request, response, socket) => (socket ?? request.socket).resetAndDestroy());
  await assert.rejects(retriedUntilGivenUp(t, relay), error =>
    error instanceof RelayUnreachable && error.message === `${NAME}'s relay refused connections for 30 s (ECONNRESET)`);
  assertRetriedEveryRetryMs(relay.seen);
});

test('a connect that answers nothing is RelayUnreachable at DIAL_MS, with no retry', WITHIN, async t => {
  const { seen, base } = await platform(t, () => {});
  const tick = fakeClock(t);
  const opening = opened(base);
  opening.catch(() => {});
  while (seen.length === 0) await turn();
  assert.deepEqual(timers, [DIAL_MS], 'one timer: the dial\'s');
  tick(DIAL_MS - 1);
  for (let i = 0; i < 5; i++) await turn();
  assert.equal(await Promise.race([opening.then(() => 'open', () => 'failed'), turn().then(() => 'pending')]),
    'pending', 'still waiting a millisecond before DIAL_MS');
  tick(1);
  await assert.rejects(opening, error =>
    error instanceof RelayUnreachable && error.message === `${NAME}'s relay took no connection in ${DIAL_MS} ms`);
  assert.equal(seen.length, 1, 'tried once');
  assert.deepEqual(timers, [DIAL_MS], 'and never slept to retry');
});
