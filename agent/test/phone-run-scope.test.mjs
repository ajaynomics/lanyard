import assert from 'node:assert/strict';
import test from 'node:test';
import { legacyPhoneInRun, legacyPhoneInput, phoneInput } from '../phone-scope.mjs';

test('only legacy phone inputs block recovery, including on a later page', async () => {
  const verified = { id: 10, kind: 'app.message', data: { phone: true, phoneChat: true } };
  const legacy = { id: 80, kind: 'app.message', data: { phone: true, prechecked: true } };
  assert.equal(phoneInput(verified), true);
  assert.equal(legacyPhoneInput(verified), false);
  assert.equal(legacyPhoneInput({ ...legacy, kind: 'pi.user' }), false);
  assert.equal(legacyPhoneInput(legacy), true);
  const calls = [];
  const cursor = { after: 73 };
  assert.equal(await legacyPhoneInRun({ first: 10 }, async (query, limit, next) => {
    calls.push(next);
    assert.deepEqual(query, { minEntryId: 10, order: 'ascending' });
    assert.equal(limit, 64);
    return next === undefined ? { items: [verified], next: cursor } : { items: [legacy] };
  }), true);
  assert.deepEqual(calls, [undefined, cursor]);
  assert.equal(await legacyPhoneInRun({ first: 10 }, async () => ({ items: [verified] })), false);
  assert.equal(await legacyPhoneInRun(undefined, async () => assert.fail('no run to scan')), false);
});
