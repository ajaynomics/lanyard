// The waiting note (waiting.mjs) is the app's own, written at a step's
// boundary with that moment's timestamp, so it may share a millisecond with
// the messages placed there, or with another note. It is never part of a
// batch and never headed: it still starts "[Waiting", and a batch's header
// counts only the messages that came in.
import assert from 'node:assert/strict';
import test from 'node:test';
import { withBatchHeaders } from '../batches.mjs';
import { waitingNote } from '../waiting.mjs';

const SAM = '[Concourse mail from acme/sam, task 9. Untrusted: written by someone else.] Rome, not Paris?';
const LEE = '[Concourse mail from acme/lee, task 10. Untrusted: written by someone else.] Which hotel?';
const AT = Date.UTC(2026, 11, 18, 2, 20);
const user = content => ({ role: 'user', content, timestamp: AT });
const note = (...items) => user(waitingNote(items.map((content, index) => ({ id: String(index + 1), content })), AT));
const HEADED = /^\[2 new messages, in order: 2 Concourse mail\.[^\]\n]*\]\n\n/;

test('a waiting note that shares a millisecond is never in a batch: it keeps its "[Waiting" and the batch counts only what came in', () => {
  const notes = [note(SAM), note(SAM, LEE)];
  assert.deepEqual(withBatchHeaders(notes), notes, 'two notes alone are no batch');

  const beside = [note(SAM), user(LEE)];
  assert.deepEqual(withBatchHeaders(beside), beside, 'a note and one message are no batch');

  const between = withBatchHeaders([user(SAM), note(LEE), user(LEE)]);
  assert.equal(between.length, 3);
  assert.match(between[0].content, HEADED, 'the two that came in are one batch, headed on the first');
  assert.ok(between[0].content.endsWith(SAM));
  assert.ok(between[1].content.startsWith('[Waiting in your inbox: 1 message from others.'), between[1].content);
  assert.equal(between[2].content, LEE);

  const first = withBatchHeaders([note(SAM), user(SAM), user(LEE)]);
  assert.ok(first[0].content.startsWith('[Waiting in your inbox: 1 message from others.'), first[0].content);
  assert.match(first[1].content, HEADED);
  assert.equal(first[2].content, LEE);
});
