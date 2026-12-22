// Why a wake's bridge exited (computers.mjs, wakeSprite). A bridge says why on
// its last stderr line, and the wake is refused with it. One that crashed ends
// in Node's version footer instead, and one a signal ended may say nothing:
// what it wrote and how it exited go to the log, for an operator (#1056: the
// footer alone said nothing), and the wake is refused as sprite_unavailable,
// as its words may carry paths or keys no person should see.
import assert from 'node:assert/strict';
import test from 'node:test';
import { destroySprite, wakeSprite } from '../computers.mjs';
import { logOnFailure } from './sprites-stand-in.mjs';

// Code that every Node process the test starts runs first.
const first = source => `--import=data:text/javascript,${encodeURIComponent(source)}`;

function withNodeOptions(t, value) {
  const before = process.env.NODE_OPTIONS;
  process.env.NODE_OPTIONS = value;
  t.after(() => { if (before === undefined) delete process.env.NODE_OPTIONS; else process.env.NODE_OPTIONS = before; });
}

function logged() {
  const lines = [];
  return { lines, onLog: text => lines.push(text) };
}

test('a wake whose bridge throws at its start is refused as sprite_unavailable, and the log has the throw and its exit code', async t => {
  withNodeOptions(t, first('throw new Error("boom at start")'));
  const log = logged();
  await assert.rejects(wakeSprite('bc-wake-1', undefined, { onLog: log.onLog }), { message: 'sprite_unavailable' });
  const said = log.lines.join('');
  assert.match(said, /^sprites-bridge wake bc-wake-1 exited \(code 1, signal none\):\n/);
  assert.match(said, /Error: boom at start/);
  assert.match(said, /Node\.js v\d+/);
});

test('a wake whose bridge a signal ended is refused as sprite_unavailable, and the log has the signal', async t => {
  // What it said last before the signal isn't why it ended.
  withNodeOptions(t, first('import { writeSync } from "node:fs"; writeSync(2, "guest files written\\n"); process.kill(process.pid, "SIGKILL")'));
  const log = logged();
  await assert.rejects(wakeSprite('bc-wake-2', undefined, { onLog: log.onLog }), { message: 'sprite_unavailable' });
  assert.match(log.lines.join(''), /^sprites-bridge wake bc-wake-2 exited \(code none, signal SIGKILL\):\nguest files written\n/);
});

test('a wake whose bridge says why on its last line is refused with that line, and nothing is logged', async t => {
  withNodeOptions(t, first('process.stderr.write("Error: retrying\\nsprite_unavailable (404 not found)\\n"); process.exit(1)'));
  const log = logged();
  await assert.rejects(wakeSprite('bc-wake-3', undefined, { onLog: log.onLog }), { message: 'sprite_unavailable (404 not found)' });
  assert.deepEqual(log.lines, []);
});

test('a wake refused for a full scope is computers_busy', async t => {
  withNodeOptions(t, first('process.stderr.write("scope_capacity_exceeded\\n"); process.exit(1)'));
  await assert.rejects(wakeSprite('bc-wake-4', undefined, { onLog: logOnFailure(t) }), { message: 'computers_busy' });
});

// A destroy's bridge, the same (#1076): it kept only the last line, so a crash
// said only Node's footer, and a signal said nothing.
test('a destroy whose bridge throws at its start is refused as sprite_unavailable, and the log has the throw and its exit code', async t => {
  withNodeOptions(t, first('throw new Error("boom at start")'));
  const log = logged();
  await assert.rejects(destroySprite('bc-destroy-1', { onLog: log.onLog }), { message: 'sprite_unavailable' });
  const said = log.lines.join('');
  assert.match(said, /^sprites-bridge destroy bc-destroy-1 exited \(code 1, signal none\):\n/);
  assert.match(said, /Error: boom at start/);
  assert.match(said, /Node\.js v\d+/);
});

test('a destroy whose bridge a signal ended is refused as sprite_unavailable, and the log has the signal', async t => {
  withNodeOptions(t, first('import { writeSync } from "node:fs"; writeSync(2, "deleting\\n"); process.kill(process.pid, "SIGKILL")'));
  const log = logged();
  await assert.rejects(destroySprite('bc-destroy-2', { onLog: log.onLog }), { message: 'sprite_unavailable' });
  assert.match(log.lines.join(''), /^sprites-bridge destroy bc-destroy-2 exited \(code none, signal SIGKILL\):\ndeleting\n/);
});

test('a destroy whose bridge says why on its last line is refused with that line, and nothing is logged', async t => {
  withNodeOptions(t, first('process.stderr.write("Error: retrying\\nsprite_unavailable (500 server error)\\n"); process.exit(1)'));
  const log = logged();
  await assert.rejects(destroySprite('bc-destroy-3', { onLog: log.onLog }), { message: 'sprite_unavailable (500 server error)' });
  assert.deepEqual(log.lines, []);
});
