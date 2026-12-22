// A text the app sent for the agent (Rails' Conversation#record_sent_text: the
// hello, the "getting set up" line, a masked code text) is kept in the thread
// as one message entry per request id: the model reads it at its next turn and
// Rails' copy shows it. Recording it starts no run and sends nothing.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import test from 'node:test';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createServer } from '../server.mjs';
import { scriptedProvider, fauxAssistantMessage as message } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';
import { nonLocalAttempts } from './local-only.mjs';

const SCOPE = { actorId: 'alice', workspaceId: 'one' };
const SIDECAR = 'synthetic-sidecar-token';
const RAILS = 'synthetic-rails-token';
const OFFER = '[Text you sent to 6045550199. Sent 2026-12-14 09:00 PST (17:00Z).]\n\nWant a short brief each morning and a wrap each evening of what got done? Say which, or both.';
const SENT = { requestId: 'sent-text:welcome:7:offer', content: OFFER, author: { sender: 'Neon' } };

async function setup(t, responses) {
  const cwd = await privateDir('sent-texts-');
  const scripted = scriptedProvider(responses);
  const running = await createServer({ storePath: join(cwd, 'store.sqlite'), sidecarToken: SIDECAR, railsToken: RAILS }, {
    ...scripted, authorize: async scope => ({ ...scope, allowed: true, cwd }),
    invoke: async () => assert.fail('recording a sent text must not call a tool') });
  t.after(() => running.close());
  const { port } = await running.listen(0);
  const root = `http://127.0.0.1:${port}/v1/conversations`;
  const post = async (path, body, scope = SCOPE) => {
    const response = await fetch(`${root}${path}`, { method: 'POST',
      headers: { authorization: `Bearer ${SIDECAR}`, 'content-type': 'application/json' }, body: JSON.stringify({ ...scope, ...body }) });
    return { status: response.status, body: await response.json() };
  };
  const { id } = (await post('', { requestId: 'create-thread' })).body;
  const record = (body = SENT, scope) => post(`/${id}/sent-texts`, body, scope);
  const entries = async () => (await running.runtime.entries(id, SCOPE)).entries;
  return { runtime: running.runtime, faux: scripted.faux, id, record, entries };
}

const ok = { status: 200, body: {} };
const error = (status, error) => ({ status, body: { error } });

test('a sent text is one entry per request id, read by the next turn; recording it starts no run', async t => {
  const prompts = [];
  const sidecar = await setup(t, [context => { prompts.push(context.messages); return message('Both it is.'); }]);

  assert.deepEqual(await Promise.all([sidecar.record(), sidecar.record()]), [ok, ok]);
  assert.deepEqual(await sidecar.record(), ok, 'the same words again are the same text');
  assert.deepEqual(await sidecar.record({ ...SENT, content: 'Different words' }), error(409, 'request_conflict'));
  assert.deepEqual(await sidecar.record({ ...SENT, author: { sender: 'Someone else' } }), error(409, 'request_conflict'));

  const entries = await sidecar.entries();
  assert.deepEqual(entries.map(({ role, content, requestId, author }) => ({ role, content, requestId, author })),
    [{ role: 'user', content: OFFER, requestId: SENT.requestId, author: SENT.author }]);
  assert.equal((await sidecar.runtime.harness.inspect(ctx)).tasks.length, 0, 'no run started');
  assert.equal(sidecar.faux.state.callCount, 0, 'the model was not asked');
  assert.equal(prompts.length, 0);

  // Her answer, "both", reaches a model that has the offer it answers.
  const submitted = await sidecar.runtime.submit(sidecar.id, { ...SCOPE, requestId: 'text:1:both', content: 'both' });
  assert.equal((await (await sidecar.runtime.harness.submission(submitted.id, ctx)).wait(ctx)).status, 'done');
  assert.equal(prompts.length, 1);
  const said = prompts[0].filter(each => each.role === 'user')
    .map(each => typeof each.content === 'string' ? each.content : each.content.map(part => part.text).join(''));
  assert.equal(said.length, 2);
  assert.equal(said[0], OFFER);
  assert.match(said[1], /both/);
  assert.equal(nonLocalAttempts(), 0);
});

test('only a sent text, by the sidecar bearer, in its own thread', async t => {
  const sidecar = await setup(t, []);
  assert.deepEqual(await sidecar.record({ ...SENT, requestId: 'voice-call-report:1' }), error(422, 'invalid_request'));
  assert.deepEqual(await sidecar.record({ ...SENT, author: { userId: '7' } }), error(422, 'invalid_author'));
  assert.deepEqual(await sidecar.record({ ...SENT, author: undefined }), error(422, 'invalid_author'));
  assert.deepEqual(await sidecar.record({ ...SENT, content: '' }), error(422, 'invalid_content'));
  assert.deepEqual(await sidecar.record({ ...SENT, model: 'x' }), error(422, 'invalid_fields'));
  assert.deepEqual(await sidecar.record(SENT, { ...SCOPE, actorId: 'mallory' }), error(404, 'not_found'));
  assert.deepEqual(await sidecar.entries(), []);
  assert.equal(sidecar.faux.state.callCount, 0);
});
