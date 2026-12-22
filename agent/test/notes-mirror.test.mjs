// Lazy, read-only mirror of Rails' current memory_lines to ~/notes/<key>.md
// when a conversation's computer is first opened: existing files (and symlinks)
// on the computer are never overwritten, invalid keys are skipped, idle or held
// computers are never woken, and failures are reported rather than swallowed.
import assert from 'node:assert/strict';
import test from 'node:test';
import http from 'node:http';
import { existsSync } from 'node:fs';
import { lstat, mkdir, readFile, readlink, symlink, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { createRuntime } from '../runtime.mjs';
import { railsCallbacks } from '../server.mjs';
import { mirrorNotes } from '../notes-mirror.mjs';
import { localEnv } from '../computers.mjs';
import { railsStandIn, definition, LOCAL_COMPUTER } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';

async function fixture(t, responses = [message('done')], overrides = {}) {
  const cwd = await privateDir('omakase-notes-mirror-');
  const provider = scriptedProvider(responses, overrides.provider);
  delete overrides.provider;
  const config = { storePath: join(cwd, 'state.sqlite'), execution: 'trusted-local-single-tenant', ...overrides };
  const rails = railsStandIn();
  const deps = { ...provider, authorize: async scope => ({ ...scope, allowed: true, cwd }),
    invoke: rails.invoke, ...overrides.deps };
  delete config.deps;
  const runtime = await createRuntime(config, deps);
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create-1' });
  return { runtime, cwd, scope, id, provider, rails };
}

test('mirrorNotes writes missing notes to ~/notes/<key>.md and never overwrites existing files or symlinks', async () => {
  const root = await privateDir('omakase-mirror-unit-');
  const env = await localEnv({ root, conversationId: 1 });
  const notesDir = join(env.cwd, 'notes');
  await mkdir(notesDir, { recursive: true });
  await writeFile(join(notesDir, 'dentist.md'), 'Local edit on computer\n');
  await symlink(join(env.cwd, 'elsewhere.md'), join(notesDir, 'dangling.md'));

  const fetched = [];
  const fetchNotes = async data => {
    fetched.push(data);
    return {
      notes: [
        { key: 'dentist', body: 'DB copy that must not overwrite local' },
        { key: 'dangling', body: 'DB copy that must not overwrite symlink' },
        { key: 'gift-ideas', body: 'Wool scarf\nSize M\n' },
        { key: '..', body: 'traversal must be refused' },
        { key: '.', body: 'dot must be refused' },
        { key: 'sub/path', body: 'slash must be refused' }
      ]
    };
  };

  await mirrorNotes(fetchNotes, { actorId: 'alice', workspaceId: 'one' }, '1', env, {});

  assert.deepEqual(fetched, [{ actorId: 'alice', workspaceId: 'one', conversationId: '1' }]);
  assert.equal(await readFile(join(notesDir, 'dentist.md'), 'utf8'), 'Local edit on computer\n');
  assert.ok((await lstat(join(notesDir, 'dangling.md'))).isSymbolicLink());
  assert.equal(await readlink(join(notesDir, 'dangling.md')), join(env.cwd, 'elsewhere.md'));
  assert.equal(await readFile(join(notesDir, 'gift-ideas.md'), 'utf8'), 'Wool scarf\nSize M\n');
  assert.equal(existsSync(join(env.cwd, 'elsewhere.md')), false, 'dangling symlink target was not created');
  assert.equal(existsSync(join(notesDir, '...md')), false);
  assert.equal(existsSync(join(notesDir, '..md')), false);
});

test('mirrorNotes creates no ~/notes directory when there are no current notes', async () => {
  const root = await privateDir('omakase-mirror-empty-');
  const env = await localEnv({ root, conversationId: 2 });

  await mirrorNotes(async () => ({ notes: [] }), { actorId: 'alice', workspaceId: 'one' }, '2', env, {});

  assert.equal(existsSync(join(env.cwd, 'notes')), false);
});

test('runtime lazily mirrors notes once at first computer use and skips idle or held computers', async t => {
  const fetched = [];
  const f = await fixture(t, [
    message('no computer used yet'),
    message([call('read', { path: 'notes/gift-ideas.md' })], { stopReason: 'toolUse' }),
    message('read it'),
    message([call('read', { path: 'notes/gift-ideas.md' })], { stopReason: 'toolUse' }),
    message('read again')
  ], {
    deps: {
      fetchNotes: async data => {
        fetched.push(data);
        return { notes: [{ key: 'gift-ideas', body: 'Wool scarf' }] };
      }
    }
  });

  // No computer configured -> fetchNotes is never called.
  const s0 = await f.runtime.submit(f.id, { ...f.scope, requestId: 'r0', content: 'hi', definition: definition() });
  await (await f.runtime.harness.submission(s0.id, ctx)).wait(ctx);
  assert.deepEqual(fetched, [], 'idle/computerless run never fetches notes');

  // Held computer -> never opened and never fetches notes.
  const heldDef = definition({ computer: { ...LOCAL_COMPUTER, notesFile: true, held: true } });
  const sHeld = await f.runtime.submit(f.id, { ...f.scope, requestId: 'r-held', content: 'hi', definition: heldDef });
  await (await f.runtime.harness.submission(sHeld.id, ctx)).wait(ctx);
  assert.deepEqual(fetched, [], 'held computer never fetches notes');

  // First real computer use -> lazily mirrors once and the tool reads the mirrored file.
  const withComp = definition({ computer: { ...LOCAL_COMPUTER, notesFile: false } });
  const s1 = await f.runtime.submit(f.id, { ...f.scope, requestId: 'r1', content: 'check notes', definition: withComp });
  await (await f.runtime.harness.submission(s1.id, ctx)).wait(ctx);
  assert.equal(fetched.length, 1);
  assert.equal(await readFile(join(f.cwd, String(f.id), 'notes/gift-ideas.md'), 'utf8'), 'Wool scarf');

  // Second computer use in the same conversation -> does not re-fetch or clobber local edits.
  await writeFile(join(f.cwd, String(f.id), 'notes/gift-ideas.md'), 'Edited on computer');
  const s2 = await f.runtime.submit(f.id, { ...f.scope, requestId: 'r2', content: 'check again', definition: withComp });
  await (await f.runtime.harness.submission(s2.id, ctx)).wait(ctx);
  assert.equal(fetched.length, 1, 'second use reuses mirror state without re-fetching');
  assert.equal(await readFile(join(f.cwd, String(f.id), 'notes/gift-ideas.md'), 'utf8'), 'Edited on computer');
});

test('runtime reports mirror failures and retries on the next computer open', async t => {
  let attempts = 0;
  const reported = [];
  const f = await fixture(t, [
    // Single-generation turn opens the computer once (generation.js), so a failed mirror is
    // recorded once in s1 instead of being immediately retried by a tool call in the same turn.
    message('first done'),
    message([call('read', { path: 'notes/dentist.md' })], { stopReason: 'toolUse' }),
    message('second done')
  ], {
    deps: {
      logError: (line, opts) => { reported.push({ line: String(line), category: opts?.category }); },
      fetchNotes: async () => {
        attempts++;
        if (attempts === 1) throw new Error('rails_down');
        return { notes: [{ key: 'dentist', body: 'Dr. Park' }] };
      }
    }
  });

  const withComp = definition({ computer: { ...LOCAL_COMPUTER, notesFile: false } });
  const s1 = await f.runtime.submit(f.id, { ...f.scope, requestId: 'r1', content: 'first', definition: withComp });
  await (await f.runtime.harness.submission(s1.id, ctx)).wait(ctx);
  assert.equal(attempts, 1);
  assert.ok(reported.some(entry => entry.category === 'notes_mirror_failed'), `expected notes_mirror_failed, got ${JSON.stringify(reported)}`);

  const s2 = await f.runtime.submit(f.id, { ...f.scope, requestId: 'r2', content: 'second', definition: withComp });
  await (await f.runtime.harness.submission(s2.id, ctx)).wait(ctx);
  assert.equal(attempts, 2);
  assert.equal(await readFile(join(f.cwd, String(f.id), 'notes/dentist.md'), 'utf8'), 'Dr. Park');
});

test('railsCallbacks.fetchNotes posts kind=notes to /agent/files with bearer auth', async t => {
  const seen = [];
  const server = http.createServer(async (request, response) => {
    const parts = [];
    for await (const chunk of request) parts.push(chunk);
    seen.push({ method: request.method, url: request.url, auth: request.headers.authorization, body: JSON.parse(Buffer.concat(parts).toString('utf8')) });
    response.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({ notes: [{ key: 'dentist', body: 'Dr. Park' }] }));
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); }));

  const callbacks = railsCallbacks({ railsUrl: `http://127.0.0.1:${server.address().port}`, railsToken: 'test-token-1234567890' });
  const reply = await callbacks.fetchNotes({ actorId: '1', workspaceId: '2', conversationId: '3' });

  assert.deepEqual(reply, { notes: [{ key: 'dentist', body: 'Dr. Park' }] });
  assert.deepEqual(seen, [{
    method: 'POST', url: '/agent/files', auth: 'Bearer test-token-1234567890',
    body: { kind: 'notes', actorId: '1', workspaceId: '2', conversationId: '3' }
  }]);
});
