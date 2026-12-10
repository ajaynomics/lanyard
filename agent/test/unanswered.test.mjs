import assert from 'node:assert/strict';
import test from 'node:test';
import { entryView } from '../runtime.mjs';

// A reply that failed says so to Rails, which shows it in the thread: the
// status that explained it is cleared by the next message.
test('a failed reply reaches Rails marked as an error; a stopped one does not', () => {
  const reply = stopReason => entryView({ id: 15, kind: 'pi.assistant', model: [{ role: 'assistant', content: [],
    stopReason, errorMessage: 'credential_missing', timestamp: 1730000000000 }] })[0];
  assert.equal(reply('error').isError, true);
  assert.equal(reply('aborted').isError, undefined);
  assert.equal(reply('stop').isError, undefined);
});
