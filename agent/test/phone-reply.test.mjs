import assert from 'node:assert/strict';
import test from 'node:test';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { SqliteStorage } from '@earendil-works/pi-durable/storage/sqlite';
import { createServer } from '../server.mjs';
import { VoiceDiagnostics } from '../voice-diagnostics.mjs';
import { privateDir } from './processes.mjs';
import { scriptedProvider, fauxAssistantMessage as message } from './scripted-provider.mjs';

async function phone(t, answer = 'Phone answer') {
  const cwd = await privateDir('phone-answer-');
  const token = 'synthetic-sidecar-token-123';
  const server = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: token, railsToken: 'synthetic-rails-token-456' }, {
    ...scriptedProvider([message(answer), message('Later written answer')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd, voiceVerified: Boolean(scope.voiceProof),
      ...(scope.voiceSpeaker ? { voiceSpeaker: { name: 'Fictional Reply Speaker', role: 'owner' } } : {}) }),
    invoke: async () => ({ status: 'done' })
  });
  t.after(() => server.close());
  const { port } = await server.listen(0);
  const headers = { authorization: `Bearer ${token}`, 'content-type': 'application/json' };
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const root = `http://127.0.0.1:${port}/v1/conversations`;
  const principal = { channel: 'voice', membershipId: '42', submissionId: '43', submissionDigest: 'a'.repeat(64) };
  const submit = (url, requestId, humanPrincipal) => fetch(url, { method: 'POST', headers,
    body: JSON.stringify({ ...scope, requestId, content: requestId, whenBusy: 'reject', humanPrincipal }) });
  const post = async (url, requestId, humanPrincipal) => {
    const response = await submit(url, requestId, humanPrincipal);
    assert.ok(response.ok, `POST failed: ${response.status}`);
    return response.json();
  };
  const { id } = await post(root, 'create');
  const route = `${root}/${id}/phone-chat-submissions`;
  const first = await post(route, 'phone', principal);
  const settled = await (await server.runtime.harness.submission(first.id, ctx)).wait(ctx);
  assert.equal(settled.status, 'done');
  const get = (submission, conversation = id, authentication = headers, signal) =>
    fetch(`${root}/${conversation}/phone-submissions/${submission}?${new URLSearchParams(scope)}`, { headers: authentication, signal });
  return { id, root, route, first, settled, server, headers, principal, submit, post, get };
}

test('the phone only speaks the answer bound to its own submission', async t => {
  const { id, root, route, first, settled, server, principal, submit, post, get } = await phone(t);
  assert.equal((await fetch(route, { method: 'POST' })).status, 401);
  assert.equal((await post(route, 'phone', principal)).id, first.id, 'a replay cannot start another turn');
  const changed = await submit(route, 'phone', { ...principal, membershipId: '43' });
  assert.equal(changed.status, 409);
  assert.deepEqual(await changed.json(), { error: 'request_conflict' });
  const later = await post(`${root}/${id}/submissions`, 'written');
  const settledLater = await (await server.runtime.harness.submission(later.id, ctx)).wait(ctx);
  assert.equal((await get(first.id, id, {})).status, 401);
  const { status, answer, diagnostics } = await (await get(first.id)).json();
  assert.deepEqual({ status, answer }, { status: 'done', answer: 'Phone answer' });
  assert.deepEqual(diagnostics, { submissionId: principal.submissionId, generations: { [diagnostics.replyGeneration]: {} },
    replyGeneration: diagnostics.replyGeneration });
  assert.ok(!JSON.stringify({ status, answer, diagnostics }).includes('Fictional Reply Speaker'));
  const task = await server.runtime.harness.commit(tx => tx.task(Number(diagnostics.replyGeneration)), ctx);
  assert.equal(task.state.outcome.result.entryId, settled.answer);
  assert.notEqual(task.state.outcome.result.entryId, settledLater.answer);
  assert.equal((await get(later.id)).status, 404);
  assert.equal((await get('999999')).status, 404);
  const other = await post(root, 'another-conversation');
  assert.equal((await get(first.id, other.id)).status, 404);
});

test('Rails gives the private poll two seconds (PiDurable#phone_reply)', () => {
  const rails = readFileSync(new URL('../../lib/durable_assistants/pi_durable.rb', import.meta.url), 'utf8');
  assert.match(rails, /def phone_reply\b[^\n]*\n[^\n]*\/phone-submissions\/[^\n]*, 16\.kilobytes, 2\)\n/);
});

for (const held of [true, false])
test(`completed private reply never looks up a ${held ? 'held' : 'rejected'} diagnostic task`, async t => {
  const { get, id, headers, first } = await phone(t);
  const release = Promise.withResolvers();
  const lookup = t.mock.method(SqliteStorage.prototype, 'task', () => {
    if (held) return release.promise;
    throw new Error('fictional unreadable task');
  });
  try {
    // Only a hang fails this, so a loaded host gets more than Rails' two
    // seconds (asserted below).
    const response = await get(first.id, id, headers, AbortSignal.timeout(10_000));
    const { status, answer, diagnostics } = await response.json();
    assert.deepEqual({ status, answer }, { status: 'done', answer: 'Phone answer' });
    assert.equal(lookup.mock.callCount(), 0, 'diagnostic I/O must not run on the reply path');
    assert.ok(diagnostics?.replyGeneration, 'an already-linked receipt still fits');
  } finally { release.resolve(undefined); }
});

for (const otherEntry of [false, true])
test(`a completed private reply with ${otherEntry ? 'the wrong' : 'no'} observed answer link omits counts`, async t => {
  const committed = VoiceDiagnostics.prototype.committed;
  t.mock.method(VoiceDiagnostics.prototype, 'committed', function ({ changes }) {
    if (!otherEntry) return;
    committed.call(this, { changes: changes.map(change => {
      const task = change.value;
      if (change.type !== 'task' || task.kind !== 'pi.generation' || task.state.outcome?.status !== 'completed') return change;
      const outcome = { ...task.state.outcome, result: { entryId: task.state.outcome.result.entryId + 1 } };
      return { ...change, value: { ...task, state: { ...task.state, outcome } } };
    }) });
  });
  const { get, first } = await phone(t);
  const response = await get(first.id);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { status: 'done', answer: 'Phone answer' });
});

for (const fits of [true, false])
test(`the private poll ${fits ? 'includes' : 'omits'} diagnostics at the UTF-8 byte limit without trimming the reply`, async t => {
  const answer = 'é' + '\u0000'.repeat(1_999);
  const { get, first } = await phone(t, answer);
  const generations = Object.fromEntries(Array.from({ length: 48 }, (_, i) => {
    const suffix = String(i).padStart(2, '0');
    return [`90000000000000${suffix}`, { [`00000000-0000-4000-8000-0000000000${suffix}`]:
      [i < (fits ? 2 : 1) ? 'absent' : 'unknown', 9_007_199_254_740_991] }];
  }));
  const reply = { status: 'done', answer };
  const diagnostics = { submissionId: '43', generations, replyGeneration: Object.keys(generations)[0] };
  const encoded = JSON.stringify({ ...reply, diagnostics });
  assert.equal(Buffer.byteLength(encoded, 'utf8'), 16 * 1_024 + (fits ? 0 : 1));
  assert.ok(encoded.length <= 16 * 1_024, 'JavaScript character length is not sufficient');
  const actual = VoiceDiagnostics.prototype.forReply;
  t.mock.method(VoiceDiagnostics.prototype, 'forReply', function (...args) {
    const receipt = actual.apply(this, args);
    return typeof receipt?.then === 'function' ? receipt.then(() => diagnostics) : diagnostics;
  });
  const response = await get(first.id);
  assert.equal(response.status, 200);
  const body = await response.text();
  assert.ok(Buffer.byteLength(body, 'utf8') <= 16 * 1_024);
  assert.deepEqual(JSON.parse(body), fits ? { ...reply, diagnostics } : reply);
});
