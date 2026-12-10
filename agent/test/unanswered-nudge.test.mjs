import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createRuntime } from '../runtime.mjs';
import { scriptedProvider, fauxAssistantMessage as message } from './scripted-provider.mjs';
import { fauxThinking as thought } from '@earendil-works/pi-ai/providers/faux';
import { privateDir } from './processes.mjs';
import { railsStandIn } from './rails-stand-in.mjs';

async function thread(t, responses, input = {}) {
  const cwd = await privateDir('omakase-unanswered-');
  const provider = scriptedProvider(responses);
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite') }, { ...provider,
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sent = await runtime.submit(id, { ...scope, requestId: 'test', content: 'test', ...input });
  const outcome = await (await runtime.harness.submission(sent.id, ctx)).wait(ctx);
  return { outcome, provider, entries: (await runtime.entries(id, scope)).entries };
}

test('a reply with only its thinking is asked once for words, and the thread shows the answer, not the nudge', async t => {
  const { outcome, provider, entries } = await thread(t, [message([thought('Looking at the message')]), message('Hi! How can I help?')]);
  assert.equal(outcome.status, 'done');
  assert.equal(provider.faux.state.callCount, 2);
  assert.equal(entries.filter(entry => entry.role === 'assistant').at(-1).content, 'Hi! How can I help?');
  assert.deepEqual(entries.filter(entry => entry.role === 'user').map(entry => entry.content), ['test']);
});

test('the nudge is asked once: a second reply with only its thinking stands', async t => {
  const { outcome, provider } = await thread(t, [message([thought('one')]), message([thought('two')]), message('never asked')]);
  assert.equal(outcome.status, 'done');
  assert.equal(provider.faux.state.callCount, 2);
});

test('an agent\'s own alarm or routine run that ends without a reply is not nudged: an empty answer is its answer', async t => {
  const { outcome, provider } = await thread(t, [message([thought('Nothing for the person')]), message('never asked')], { quietOk: true });
  assert.equal(outcome.status, 'done');
  assert.equal(provider.faux.state.callCount, 1);
});
