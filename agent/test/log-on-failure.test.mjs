// A sprite test's bridge and relay lines are kept, and printed only when the
// test fails (logOnFailure, sprites-stand-in.mjs), so a failure on CI says who
// broke the connection (#764) and a pass prints nothing.
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const FIXTURE = fileURLToPath(new URL('./fixtures/log-on-failure.mjs', import.meta.url));

test('a failing sprite test prints its bridge lines, and a passing one prints none', () => {
  const env = { ...process.env };
  delete env.NODE_OPTIONS;
  delete env.NODE_TEST_CONTEXT;
  const run = spawnSync(process.execPath, ['--test', '--test-reporter=spec', FIXTURE], { env, encoding: 'utf8', timeout: 60_000 });
  const said = run.stdout + run.stderr;
  assert.equal(run.status, 1, said);
  assert.match(said, /sprites-bridge wake lf-shown exited \(code 1, signal none\)/);
  assert.match(said, /Error: boom at start/);
  assert.doesNotMatch(said, /lf-quiet/);
});
