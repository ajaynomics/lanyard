import assert from 'node:assert/strict';
import test from 'node:test';
import { readdir } from 'node:fs/promises';
import { join } from 'node:path';
import * as sessionFiles from '../session-file.mjs';
import { createRuntime } from '../runtime.mjs';
import { spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';

// A conversation's history as pi's session file is read from the store when
// asked for (GET /v1/conversations/:id/export), and written nowhere else: a
// store commit makes no call to the agent's computer for it.

const SPRITES = ['SPRITES_URL', 'SPRITES_TOKEN', 'SPRITES_IMAGE'];
const scope = { actorId: 'alice', workspaceId: 'one' };

test("a run on the agent's own Sprite leaves no session file there, and the export still serves pi's file from the store", async t => {
  const api = await spritesStandIn(await privateDir('omakase-export-only-'));
  const before = Object.fromEntries(SPRITES.map(name => [name, process.env[name]]));
  Object.assign(process.env, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-export-only-bot-');
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image } }, {
    ...scriptedProvider([message(call('bash', { command: 'echo tool-said-this' }), { stopReason: 'toolUse' }), message('all done'), message('second reply')]),
    authorize: async s => ({ ...s, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {} });
  t.after(async () => {
    await api.close();
    for (const [name, value] of Object.entries(before)) value === undefined ? delete process.env[name] : (process.env[name] = value);
  });
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  for (const [requestId, content] of [['one', 'please echo'], ['two', 'and again']]) {
    const sub = await runtime.submit(id, { ...scope, requestId, content, definition: definition({ computer: { provider: 'sprites', name: 'se-a' } }) });
    assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  }
  const lines = (await Array.fromAsync(await runtime.export(id, scope))).map(line => JSON.parse(JSON.stringify(line)));
  // Closing waits for any write still going, so what is on the Sprite now is all there will be.
  await runtime.close();

  assert.deepEqual([lines[0].type, lines[0].version], ['session', 3]);
  const said = JSON.stringify(lines);
  for (const words of ['please echo', 'tool-said-this', 'all done', 'second reply']) assert.ok(said.includes(words), words);
  assert.deepEqual(await readdir(join(api.homeOf(`se-a-c${id}`), '.pi', 'agent', 'sessions')).catch(error => error.code), 'ENOENT');
});

// The class behind the old mirror's load: a store commit that reads the
// conversation back from its first entry, a page at a time, on the event loop.
test('a commit on a conversation with many entries reads none of it back: no rebuild runs on commit', async t => {
  const api = await spritesStandIn(await privateDir('omakase-no-rebuild-'));
  const before = Object.fromEntries(SPRITES.map(name => [name, process.env[name]]));
  Object.assign(process.env, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const cwd = await privateDir('omakase-no-rebuild-bot-');
  const steps = Array.from({ length: 12 }, (_, i) => message(call('bash', { command: `echo step-${i}` }), { stopReason: 'toolUse' }));
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), sprites: { token: api.token, image: api.image } }, {
    ...scriptedProvider([...steps, message('first done'), message('second done')]),
    authorize: async s => ({ ...s, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {} });
  t.after(async () => {
    await api.close();
    for (const [name, value] of Object.entries(before)) value === undefined ? delete process.env[name] : (process.env[name] = value);
  });
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const submit = async (requestId, content) => {
    const sub = await runtime.submit(id, { ...scope, requestId, content, definition: definition({ computer: { provider: 'sprites', name: 'se-b' } }) });
    assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  };
  // Every read of the history from its start through the runtime's harness, as each commit lands.
  const fromStart = [], conversation = runtime.harness.conversation.bind(runtime.harness);
  runtime.harness.conversation = async (...args) => {
    const found = await conversation(...args), entries = found.entries.bind(found);
    found.entries = (query, ...rest) => {
      if (query?.order === 'ascending' && query.minEntryId === undefined) fromStart.push(query);
      return entries(query, ...rest);
    };
    return found;
  };
  await submit('one', 'take twelve steps');
  await submit('two', 'and once more');
  await runtime.close();
  assert.deepEqual(fromStart, []);
});

test("session-file.mjs is the export's generator alone: nothing is left to write a file on a computer", () => {
  assert.deepEqual(Object.keys(sessionFiles).sort(), ['SESSION_CWD', 'SESSION_VERSION', 'sessionFile']);
});
