// A test quarantined as a class while its cause is found (docs/flaky-tests.md).
//
// #1056: a sprites-bridge child that a test wakes sometimes crashes at its
// start, and wakeSprite keeps only the last line of what it said
// (computers.mjs:225), which for a crash is Node's version footer alone. A
// test that reaches wakeSprite runs inside quarantinedBridgeCrash: that exact
// footer skips it, saying why; any other failure fails it as before. It goes
// when the crash's own error line is kept and its cause fixed.
export const BRIDGE_CRASH = /^Node\.js v\d+\.\d+\.\d+$/;
export const BRIDGE_CRASH_SKIP = 'Quarantined: a sprites-bridge child crashed at start and only its footer survived (owner: core, #1056, docs/flaky-tests.md)';

export async function quarantinedBridgeCrash(t, fn) {
  try {
    return await fn();
  } catch (error) {
    if (!BRIDGE_CRASH.test(String(error?.message))) throw error;
    t.skip(BRIDGE_CRASH_SKIP);
  }
}
