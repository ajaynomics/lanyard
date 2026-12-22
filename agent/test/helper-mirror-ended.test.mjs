// A helper's mirror after its run has ended (GlitchTip 2539): Stop, an abort or a
// sidecar shutdown ends the task's invocation, its signal aborts, and every read it
// makes rejects from then on (pi-durable's scheduler #end). The final read then fails
// by design, so it is logged but not reported. Any read or progress failure while the
// run is live still reports helper_mirror_failed.
import assert from 'node:assert/strict';
import test from 'node:test';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { mirror, mirrorFailed } from '../subagent.mjs';

const ended = () => { const controller = new AbortController(); controller.abort(new Error('ended')); return controller.signal; };
const live = () => new AbortController().signal;

async function stopped(signal, failure) {
  const logged = [];
  const watch = { value: {}, start: () => {}, stop: async () => {} };
  const stop = await mirror(async () => { throw failure; }, { signal, watchDoc: async () => watch }, ctx, 7,
    slot => ({ output: '' }), async () => {}, 5, undefined, (line, opts) => logged.push({ line: String(line), category: opts?.category }));
  await stop();
  return logged;
}

test("a mirror stopped after its run ended reports nothing for the final read the ended run refused", async () => {
  // The ended invocation's own error is a plain Error; a read cut off by the abort is an AbortError.
  for (const failure of [new Error('Task 1 invocation has ended'), new DOMException('aborted', 'AbortError')]) {
    const logged = await stopped(ended(), failure);
    assert.deepEqual(logged.filter(each => each.category), [], JSON.stringify(logged));
    assert.equal(logged.length, 1, 'still logged');
    assert.match(logged[0].line, /helper mirror final read failed for child 7: .+ \(its run had ended\)/);
  }
});

test('a final read that fails while the run is live still reports helper_mirror_failed', async () => {
  for (const signal of [live(), undefined]) {
    const logged = await stopped(signal, new Error('store read failed'));
    assert.deepEqual(logged.map(each => each.category), ['helper_mirror_failed']);
    assert.match(logged[0].line, /final read failed for child 7: Error: store read failed$/);
  }
});

test("a helper's progress report reports helper_mirror_failed while its run is live, and is only logged once it has ended", () => {
  const logged = [];
  const logError = (line, opts) => logged.push({ line, category: opts?.category });
  mirrorFailed(live(), logError, 'sidecar: ERROR: helper toolu_h progress report failed', new TypeError('x'));
  mirrorFailed(ended(), logError, 'sidecar: ERROR: helper toolu_h progress report failed', new TypeError('x'));
  assert.deepEqual(logged, [
    { line: 'sidecar: ERROR: helper toolu_h progress report failed: TypeError: x', category: 'helper_mirror_failed' },
    { line: 'sidecar: ERROR: helper toolu_h progress report failed: TypeError: x (its run had ended)', category: undefined }
  ]);
});
