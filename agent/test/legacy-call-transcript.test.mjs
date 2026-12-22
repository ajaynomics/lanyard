import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { copyFile, mkdir, writeFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { getCurrentTools } from '@earendil-works/pi-ai/utils/transcript';
import { obj } from '@earendil-works/pi-schema';
import { Harness, createRegistry, defineExtension, defineTool } from '@earendil-works/pi-durable';
import { openNodeSqliteStorage } from '@earendil-works/pi-durable/storage/sqlite/node';
import { legacyCallTranscript } from '../legacy-call-transcript.mjs';
import { installUserEntryProjection } from '../patches.mjs';
import { createServer } from '../server.mjs';
import { client, privateDir } from './processes.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { nonLocalAttempts } from './local-only.mjs';

const sources = [
  ['postcall-one', 'app.message', 'voice-call:10', true],
  ['postcall-held', 'app.message', 'voice-call:11:held', true],
  ['postcall-held-again', 'app.message', 'voice-call:12:held:held', true],
  ['same-id-on-generic-route', 'app.message', 'voice-call:10', undefined],
  ['invalid-held-lineage', 'app.message', 'voice-call:11:not-held', true],
  ['relay-user', 'app.message', 'call:session:tool', true],
  ['ambiguous-import', 'app.carried', 'voice-call:12', true]
];
const excluded = sources.slice(0, 3).map(([text]) => text);
const retained = sources.slice(3).map(([text]) => text).concat('summary-already-kept');
const syntheticBody = label => `[Phone call from test.] Transcript unavailable (fixture ${label})`;
const user = (text, timestamp) => ({ role: 'user', content: syntheticBody(text), timestamp });
const transient = () => message('', { stopReason: 'error', errorMessage: '503 service temporarily unavailable (overloaded)' });
const fixtureTools = defineExtension({ name: 'fixture.legacy-reads', tools: [defineTool({ name: 'fixture_read',
  description: 'Return a test value', parameters: obj({}), replay: 'safe', execute: () => ({ output: [{ type: 'text', text: 'fixture-tool-result' }] }) })] });

async function open(path, provider, filter) {
  const registry = createRegistry();
  registry.install(fixtureTools);
  return Harness.open(await openNodeSqliteStorage(path), { models: provider.models, registry, omitUserEntry: filter,
    settings: { retry: { enabled: true, maxRetries: 1, baseDelayMs: 1 }, compaction: { keepRecentTokens: 1 } }
  }, ctx);
}

async function seed(path, provider) {
  const harness = await open(path, provider);
  try {
    const conversation = await harness.root(ctx, { agent: { model: provider.model, extensions: [fixtureTools] } });
    await conversation.commit(async tx => {
      let first;
      for (const [position, [label, kind, requestId, phone]] of sources.entries()) {
        const entry = await tx.appendEntry(conversation.id, { kind, data: { requestId, ...(phone && { phone }) }, model: [user(label, position + 1)] });
        first ??= entry.id;
      }
      await tx.appendEntry(conversation.id, { kind: 'pi.compaction', head: first, data: { reason: 'manual' }, model: [user('summary-already-kept', 10)] });
      await tx.appendEntry(conversation.id, { kind: 'pi.assistant', model: [message('existing-reply')] });
    }, ctx);
    return conversation.id;
  } finally {
    await harness.close(ctx);
  }
}

const contains = (messages, label) => JSON.stringify(messages).includes(syntheticBody(label));
const transientStage = [transient, () => message(call('fixture_read', {}), { stopReason: 'toolUse' }), () => message('tool-used')];

for (const filter of [undefined, legacyCallTranscript]) test(`native SQLite generation, retry and compaction ${filter ? 'exclude marked inputs' : 'stay raw without the hook'}`, async t => {
  const path = join(await privateDir('legacy-transcript-'), 'durable.sqlite');
  const requests = [], summaries = [];
  const provider = scriptedProvider([...transientStage.map(response => request => {
    requests.push(request.messages);
    return response();
  }), ...[transient, () => message('new compacted summary')].map(response => request => {
    summaries.push(request.messages);
    return response();
  })]);
  const id = await seed(path, provider);
  const harness = await open(path, provider, filter);
  t.after(() => harness.close(ctx));
  const conversation = await harness.conversation(id, ctx);
  const submission = await conversation.submit({ type: 'input', content: 'next question' }, ctx);
  assert.equal((await submission.wait(ctx)).status, 'done');
  assert.equal(requests.length, 3, 'generation attempted, retried, and consumed its tool result');
  assert.deepEqual(getCurrentTools(requests[1]).map(tool => tool.name), ['fixture_read']);
  const secondRound = requests[2];
  const callAt = secondRound.findIndex(item => item.role === 'assistant' && item.stopReason === 'toolUse');
  assert.ok(callAt >= 0);
  assert.equal(secondRound[callAt + 1]?.role, 'toolResult');
  assert.equal(secondRound[callAt + 1]?.toolCallId, secondRound[callAt].content[0].id);
  const task = await conversation.compact(undefined, ctx);
  assert.equal((await harness.waitForTask(task, ctx)).state.outcome.status, 'completed');
  assert.equal(summaries.length, 2, 'native summary request was retried');
  for (const messages of [...requests, ...summaries]) {
    for (const label of excluded) assert.equal(contains(messages, label), !filter, 'legacy exclusion');
    for (const label of retained) assert.equal(contains(messages, label), true, 'unrelated or ambiguous context retained');
  }
  for (const summary of summaries) {
    const source = JSON.stringify(summary);
    const callIndex = source.indexOf('[Assistant tool calls]: fixture_read(');
    assert.ok(callIndex >= 0 && source.indexOf('[Tool result]: fixture-tool-result') > callIndex, 'serializer kept call before result');
  }
  const raw = (await conversation.entries({ order: 'ascending' }, 100, undefined, ctx)).items;
  const historical = await conversation.context(ctx, { at: raw.findLast(entry => entry.kind === 'pi.assistant').id });
  for (const label of [...excluded, ...retained]) {
    assert.equal(contains(raw, label), true, 'raw transcript and summary retained');
    assert.equal(contains(historical.messages, label), true, 'public historical context stays raw');
  }
  assert.equal(nonLocalAttempts(), 0);
});

test('the private route supplies provenance; a body flag on the generic route cannot', async t => {
  const cwd = await privateDir('legacy-transcript-route-');
  const config = { storePath: join(cwd, 'durable.sqlite'), sidecarToken: 'synthetic-test-token', execution: 'trusted-local-single-tenant' };
  const provider = scriptedProvider([message('generic replied'), message('relay replied'), message('ordinary replied')]);
  const app = await createServer(config, { ...provider, authorize: async scope => ({ ...scope, allowed: true, cwd,
    voiceVerified: Boolean(scope.voiceProof), ...(scope.voiceSpeaker ? { voiceSpeaker: { name: null, role: 'member' } } : {}) }),
    invoke: async () => ({ status: 'done', result: {} }) });
  t.after(() => app.close());
  assert.deepEqual(app.readiness(), { ready: true });
  const { port } = await app.listen(0);
  const api = client({ url: `http://127.0.0.1:${port}` }, config);
  const { body: { id } } = await api('/v1/conversations', { requestId: 'new' });
  const submit = async (route, requestId) => {
    const reply = await api(`/v1/conversations/${id}/${route}`, { requestId, whenBusy: 'reject', content: syntheticBody(requestId),
      phone: true, humanPrincipal: { channel: 'voice', membershipId: '42', submissionId: '43', submissionDigest: 'a'.repeat(64) } });
    assert.equal(reply.status, 202);
    return (await app.runtime.harness.submission(reply.body.id, ctx)).wait(ctx);
  };
  assert.equal((await submit('submissions', 'voice-call:20')).status, 'done');
  assert.equal((await submit('phone-chat-submissions', 'voice-call:21:held:held')).status, 'unanswered');
  assert.equal((await submit('phone-chat-submissions', 'call:session:tool')).status, 'done');
  assert.equal((await submit('submissions', 'ordinary')).status, 'done');
  const conversation = await app.runtime.harness.conversation(id, ctx);
  const raw = (await conversation.entries({ order: 'ascending' }, 100, undefined, ctx)).items;
  const byRequest = key => raw.find(entry => entry.kind === 'app.message' && entry.data.requestId === key);
  assert.equal(byRequest('voice-call:20').data.phone, undefined);
  assert.equal(byRequest('voice-call:20').data.humanPrincipal, undefined);
  assert.equal(byRequest('voice-call:21:held:held').data.phone, true);
  assert.equal(contains(raw, 'voice-call:21:held:held'), true);
  assert.equal(provider.faux.state.callCount, 3);
  assert.equal(nonLocalAttempts(), 0);
});

test('the installed projection is complete and repeatable', () => {
  assert.equal(Harness.userEntryProjection, 1);
  assert.equal(installUserEntryProjection(), 0);
});

for (const compaction of [false, true]) test(`${compaction ? 'native compaction' : 'generation'} re-reads projected context after a restart`, async t => {
  const path = join(await privateDir('legacy-transcript-restart-'), 'durable.sqlite');
  const entered = Promise.withResolvers();
  const before = scriptedProvider([async (request, options) => {
    entered.resolve(request.messages);
    await new Promise(resolve => {
      if (options.signal.aborted) resolve();
      else options.signal.addEventListener('abort', resolve, { once: true });
    });
    return message('', { stopReason: 'aborted' });
  }]);
  const id = await seed(path, before);
  const old = await open(path, before);
  let idToResume;
  try {
    const conversation = await old.conversation(id, ctx);
    idToResume = compaction ? await conversation.compact(undefined, ctx) :
      (await conversation.submit({ type: 'input', content: 'restart question' }, ctx)).id;
    assert.equal(contains(await entered.promise, excluded[0]), true, 'the old request is deliberately unfiltered');
  } finally {
    await old.close(ctx);
  }

  const resumed = [];
  const after = scriptedProvider([request => { resumed.push(request.messages); return message('recovered summary'); }]);
  const reopened = await open(path, after, legacyCallTranscript);
  t.after(() => reopened.close(ctx));
  if (compaction) assert.equal((await reopened.waitForTask(idToResume, ctx)).state.outcome.status, 'completed');
  else assert.equal((await (await reopened.submission(idToResume, ctx)).wait(ctx)).status, 'done');
  assert.equal(resumed.length, 1);
  for (const label of excluded) assert.equal(contains(resumed[0], label), false, 'resumed request excludes legacy inputs');
  for (const label of retained) assert.equal(contains(resumed[0], label), true, 'resumed request retained ambiguous history');
  assert.equal(nonLocalAttempts(), 0);
});

test('an absent, wrong-version or changed Durable source is refused', async () => {
  const base = await privateDir('legacy-transcript-drift-');
  const pkg = 'node_modules/@earendil-works/pi-durable';
  const installed = fileURLToPath(new URL(`../${pkg}/`, import.meta.url));
  const dest = join(base, pkg);
  assert.throws(() => installUserEntryProjection(base), { code: 'ENOENT' });
  await mkdir(join(dest, 'dist/harness'), { recursive: true });
  await writeFile(join(dest, 'package.json'), '{"version":"1.6.2"}');
  assert.throws(() => installUserEntryProjection(base), /requires pi-durable 1\.10\.0/);
  await copyFile(join(installed, 'package.json'), join(dest, 'package.json'));
  for (const name of ['harness', 'scheduler', 'context', 'compaction'])
    await copyFile(join(installed, `dist/harness/${name}.js`), join(dest, `dist/harness/${name}.js`));
  await writeFile(join(dest, 'dist/harness/generation.js'), '// Synthetic drift\n');
  assert.throws(() => installUserEntryProjection(base), /source changed: generation\.js/);
});
