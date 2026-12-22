// A deleted agent's conversations are forgotten (forget.mjs): forget stops the work and records them, and the
// next start deletes every row of each tree, helpers included, in one
// transaction. Another agent's rows are untouched. The real pi-durable store,
// a scripted model and a Rails stand-in: no request leaves the process.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { openNodeSqliteStorage } from '@earendil-works/pi-durable/storage/sqlite/node';
import { createRuntime } from '../runtime.mjs';
import { FORGET_SCHEMA, FORGET_ALERT_MS, treeOf } from '../forget.mjs';
import { Admission, Definitions, Helpers } from '../state.mjs';
import { HELPER_INSTRUCTIONS } from '../subagent.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

const alice = { actorId: 'alice', workspaceId: 'one' };
const bob = { actorId: 'bob', workspaceId: 'two' };
// The same person's other agent, as "New agent from here" makes one.
const hers = { actorId: 'alice', workspaceId: 'three' };
const toolUse = (name, args, id) => message(call(name, args, { id }), { stopReason: 'toolUse' });
const until = (fn, what) => waitFor(fn, 8000, what, 10);

// The agent starts a helper that waits on a question; anyone else is answered.
function answers() {
  const parent = [toolUse('subagent', { task: 'Job F: ask.', background: true }, 'toolu_h'), message('On it.')];
  return Array.from({ length: 32 }, () => context => {
    const text = JSON.stringify(context);
    if (text.includes(HELPER_INSTRUCTIONS)) return toolUse('ask', { question: 'Tea?' }, 'toolu_a');
    if (text.includes('start it')) return parent.shift() ?? message('Done.');
    return message('Hello.');
  });
}

async function open(t, cwd, provider = scriptedProvider(answers())) {
  const rails = railsStandIn();
  const config = { storePath: join(cwd, 'state.sqlite'), limits: { frameIntervalMs: 20, helperRetryMs: 20 } };
  const runtime = await createRuntime(config, { ...provider, invoke: rails.invoke, helper: async () => null,
    authorize: async requested => ({ ...requested, allowed: [alice, bob, hers].some(s => s.actorId === requested.actorId && s.workspaceId === requested.workspaceId), cwd }) });
  let closed = false;
  const close = async () => { if (!closed) { closed = true; await runtime.close(); } };
  t.after(close);
  return { runtime, close, rails, file: config.storePath };
}

// Every row a tree holds, read from the file itself.
function rowsOf(file, tree) {
  const db = new DatabaseSync(file, { readOnly: true });
  try {
    const of = (sql, list) => db.prepare(`${sql} IN (SELECT value FROM json_each(?)) ORDER BY 1`).all(JSON.stringify(list)).map(row => JSON.stringify(row));
    const c = tree.conversations, t = tree.tasks;
    const documents = db.prepare(`SELECT id FROM documents WHERE (scope_kind = 'conversation' AND owner_id IN (SELECT value FROM json_each(?)))
      OR (scope_kind = 'task' AND owner_id IN (SELECT value FROM json_each(?)))`).all(JSON.stringify(c), JSON.stringify(t)).map(row => row.id);
    const rows = {
      conversations: of('SELECT * FROM conversations WHERE id', c),
      entries: of('SELECT * FROM entries WHERE conversation_id', c),
      tasks: of('SELECT * FROM tasks WHERE conversation_id', c),
      submissions: of('SELECT * FROM submissions WHERE conversation_id', c),
      documents: of('SELECT * FROM documents WHERE id', documents),
      document_revisions: of('SELECT * FROM document_revisions WHERE document_id', documents)
    };
    const ids = Object.entries(rows).filter(([table]) => table !== 'document_revisions').flatMap(([, list]) => list.map(row => JSON.parse(row).id));
    return { ...rows, record_ids: of('SELECT * FROM record_ids WHERE id', ids) };
  } finally { db.close(); }
}
const reading = file => {
  const db = new DatabaseSync(file, { readOnly: true });
  return { db, all: async (sql, ...params) => db.prepare(sql).all(...params) };
};
const treeIn = async (file, id) => { const r = reading(file); try { return await treeOf(r, [id]); } finally { r.db.close(); } };
const waiting = file => { const db = new DatabaseSync(file, { readOnly: true }); try { return db.prepare('SELECT * FROM app_forget').all(); } finally { db.close(); } };
const count = rows => Object.values(rows).reduce((sum, list) => sum + list.length, 0);

test('the tables forget.mjs deletes from are pi-durable 1.10.0\'s, column for column', async () => {
  const cwd = await privateDir('omakase-forget-schema-');
  const storage = await openNodeSqliteStorage(join(cwd, 'state.sqlite'));
  await storage.close(ctx);
  const db = new DatabaseSync(join(cwd, 'state.sqlite'), { readOnly: true });
  try {
    const tables = db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").all().map(row => row.name);
    assert.deepEqual(tables, Object.keys(FORGET_SCHEMA.tables).sort(), 'a table added, renamed or dropped: read the new schema before forgetting by it');
    for (const [table, columns] of Object.entries(FORGET_SCHEMA.tables)) {
      if (columns) assert.deepEqual(db.prepare(`PRAGMA table_info(${table})`).all().map(column => column.name), columns, table);
    }
    assert.equal(db.prepare('SELECT max(version) AS version FROM durable_schema').get().version, FORGET_SCHEMA.version);
  } finally { db.close(); }
});

test('a deleted agent\'s conversation and its helper are gone after a restart, and another agent\'s are untouched', async t => {
  const cwd = await privateDir('omakase-forget-');
  const first = await open(t, cwd);
  const mine = (await first.runtime.create({ ...alice, requestId: 'create' })).id;
  const theirs = (await first.runtime.create({ ...bob, requestId: 'create' })).id;
  await first.runtime.submit(mine, { ...alice, requestId: 'go', content: 'start it', definition: definition() });
  const answered = await first.runtime.submit(theirs, { ...bob, requestId: 'hi', content: 'hello', definition: definition() });
  await (await first.runtime.harness.submission(answered.id, ctx)).wait(ctx);
  await until(async () => (await treeIn(first.file, mine)).conversations.length === 2, 'the helper never started');
  const tree = await treeIn(first.file, mine), other = await treeIn(first.file, theirs);
  const before = rowsOf(first.file, other);

  assert.deepEqual(await first.runtime.forget(String(mine), alice), { forgetting: true });
  assert.equal((await first.runtime.forgotten()).waiting, 1);
  // Nothing is deleted under a running Harness: only stopped, and its keys gone.
  assert.ok(count(rowsOf(first.file, tree)) > 0);
  await until(async () => (await first.runtime.harness.inspect(ctx)).tasks.every(task => !tree.tasks.includes(task.record.id)), 'its work never stopped');
  assert.deepEqual((await first.runtime.harness.snapshot(Helpers, ctx)).byCall, {});
  await first.close();

  const second = await open(t, cwd);
  assert.deepEqual(rowsOf(second.file, tree), { conversations: [], entries: [], tasks: [], submissions: [], documents: [], document_revisions: [], record_ids: [] });
  assert.deepEqual(rowsOf(second.file, other), before);
  assert.deepEqual(waiting(second.file), []);
  assert.deepEqual(await second.runtime.forgotten(), { waiting: 0 });
  const admission = await second.runtime.harness.snapshot(Admission, ctx);
  assert.deepEqual(Object.values(admission.conversations).map(made => made.id), [theirs]);
  assert.ok(Object.values(admission.sessions).every(id => !tree.conversations.includes(id)));
  assert.deepEqual(Object.keys((await second.runtime.harness.snapshot(Definitions, ctx)).conversations), [String(theirs)]);
  await assert.rejects(second.runtime.snapshot(String(mine), alice), { status: 404 });
  // The other agent goes on as before.
  const again = await second.runtime.submit(theirs, { ...bob, requestId: 'again', content: 'hello again' });
  assert.equal((await (await second.runtime.harness.submission(again.id, ctx)).wait(ctx)).status, 'done');
});

test('deleting an agent mid-reply stops the reply, keeps the runtime up, and leaves no row after a restart', async t => {
  const cwd = await privateDir('omakase-forget-busy-');
  const first = await open(t, cwd, scriptedProvider([message('word '.repeat(400))], { tokensPerSecond: 50 }));
  const { id } = await first.runtime.create({ ...alice, requestId: 'create' });
  const reply = await first.runtime.submit(id, { ...alice, requestId: 'long', content: 'a long one', definition: definition() });
  await until(async () => (await first.runtime.snapshot(id, alice)).status === 'running', 'the reply never started');
  const tree = await treeIn(first.file, id);

  await first.runtime.forget(String(id), alice);
  const ended = await (await first.runtime.harness.submission(reply.id, ctx)).wait(ctx);
  assert.deepEqual([ended.status, ended.reason], ['unanswered', 'aborted']);
  assert.ok(count(rowsOf(first.file, tree)) > 0);
  await first.close();

  const second = await open(t, cwd);
  assert.equal(count(rowsOf(second.file, tree)), 0);
  assert.deepEqual(waiting(second.file), []);
});

test('a crash after forget is recorded still forgets it at the next start, keys too', async t => {
  const cwd = await privateDir('omakase-forget-crash-');
  const first = await open(t, cwd);
  const { id } = await first.runtime.create({ ...alice, requestId: 'create' });
  const answered = await first.runtime.submit(id, { ...alice, requestId: 'hi', content: 'hello', definition: definition() });
  await (await first.runtime.harness.submission(answered.id, ctx)).wait(ctx);
  const tree = await treeIn(first.file, id);
  await first.close();
  // As forget leaves it if the process ends right after its record: nothing stopped, no key dropped.
  const db = new DatabaseSync(first.file);
  db.prepare("INSERT INTO app_forget (kind, id, requested_at, state) VALUES ('conversation', ?, ?, 'waiting')").run(id, Date.now() - FORGET_ALERT_MS - 1);
  db.close();

  const second = await open(t, cwd);
  assert.equal(count(rowsOf(second.file, tree)), 0);
  assert.deepEqual((await second.runtime.harness.snapshot(Admission, ctx)).conversations, {});
  assert.deepEqual((await second.runtime.harness.snapshot(Definitions, ctx)).byDigest, {});
});

test('another agent\'s thread forked from a deleted one keeps what it reads, and nothing past it', async t => {
  const cwd = await privateDir('omakase-forget-fork-');
  const first = await open(t, cwd);
  const { id } = await first.runtime.create({ ...alice, requestId: 'create' });
  for (const requestId of ['one', 'two']) {
    const sent = await first.runtime.submit(id, { ...alice, requestId, content: `hello ${requestId}`, definition: definition() });
    await (await first.runtime.harness.submission(sent.id, ctx)).wait(ctx);
  }
  const entries = (await first.runtime.entries(id, alice)).entries;
  const at = entries.find(entry => entry.content === 'hello one').entryId;
  const fork = (await first.runtime.fork(id, { ...alice, requestId: 'fork', at, into: { workspaceId: hers.workspaceId, cwd } })).id;
  const read = (await first.runtime.entries(fork, hers)).entries;
  assert.ok(read.length > 0);
  const tree = await treeIn(first.file, id);
  const readable = rowsOf(first.file, tree).entries.filter(row => { const { id: entry, conversation_id: of } = JSON.parse(row); return of === id && entry <= at; });
  await first.runtime.forget(String(id), alice);
  await first.close();

  const second = await open(t, cwd);
  assert.deepEqual((await second.runtime.entries(fork, hers)).entries, read);
  const left = rowsOf(second.file, tree);
  assert.equal(left.conversations.length, 1);
  // Exactly the entries the fork reads, every one up to the fork point, and none after it.
  assert.ok(readable.length > 0);
  assert.deepEqual(left.entries, readable);
  assert.deepEqual([left.tasks, left.submissions, left.documents], [[], [], []]);
  // Kept for the fork, not waiting: the week's alert stays quiet while the fork reads it.
  assert.deepEqual(await second.runtime.forgotten(), { waiting: 0 });
});

// What a fork kept goes once no fork reads it, so nothing is left behind.
test('what a fork kept goes once that fork is deleted too', async t => {
  const cwd = await privateDir('omakase-forget-fork-gone-');
  const first = await open(t, cwd);
  const { id } = await first.runtime.create({ ...alice, requestId: 'create' });
  const sent = await first.runtime.submit(id, { ...alice, requestId: 'one', content: 'hello one', definition: definition() });
  await (await first.runtime.harness.submission(sent.id, ctx)).wait(ctx);
  const at = (await first.runtime.entries(id, alice)).entries.at(-1).entryId;
  const fork = (await first.runtime.fork(id, { ...alice, requestId: 'fork', at, into: { workspaceId: hers.workspaceId, cwd } })).id;
  const tree = await treeIn(first.file, id), forked = await treeIn(first.file, fork);
  await first.runtime.forget(String(id), alice);
  await first.close();

  const second = await open(t, cwd);
  assert.equal(rowsOf(second.file, tree).conversations.length, 1, 'kept while the fork reads it');
  await second.runtime.forget(String(fork), hers);
  await second.close();

  const third = await open(t, cwd);
  assert.equal(count(rowsOf(third.file, tree)), 0);
  assert.equal(count(rowsOf(third.file, forked)), 0);
  assert.deepEqual(waiting(third.file), []);
});

test('what still waits for a restart says since when', async t => {
  const cwd = await privateDir('omakase-forget-wait-');
  const first = await open(t, cwd);
  assert.deepEqual(await first.runtime.forgotten(), { waiting: 0 });
  const { id } = await first.runtime.create({ ...alice, requestId: 'create' });
  await assert.rejects(first.runtime.forget(String(id), bob), { status: 404 });
  assert.deepEqual(await first.runtime.forgotten(), { waiting: 0 });
  await first.runtime.forget(String(id), alice);
  await first.runtime.forget(String(id), alice);
  const { waiting: left, since } = await first.runtime.forgotten();
  assert.equal(left, 1);
  assert.ok(Math.abs(Date.parse(since) - Date.now()) < 60_000);
});
