// Forgetting a deleted agent's conversations. pi-durable has no delete, and its scheduler keeps live state in
// memory, so nothing is deleted under a running Harness:
//
//   1. forget (DELETE /v1/conversations/:id) records the conversation in
//      app_forget, in the store itself, stops its tree's work and drops its
//      keys from the session documents (forgetKeys);
//   2. the next start, before Harness.open, deletes every row of each recorded
//      tree in one transaction (purgeForgotten), and every start after it what
//      a fork kept and no fork reads any longer;
//   3. after Harness.open, the session documents lose that tree's keys again,
//      for a crash between 1's record and its commit (keysForgotten).
//
// A tree is the conversation, the conversations its tasks or it own (helpers),
// to a fixpoint, and every task in them. pi-durable 1.10.0 keeps no foreign
// keys, so its tables are walked here by hand (FORGET_SCHEMA, pinned by
// test/forget.test.mjs against the real schema). A fork reads its parent's
// entries up to the fork point (storage.js readConversation's parent walk), so
// a conversation outside the tree forked from one in it keeps that parent's
// row and entries up to the point it reads, nothing else, recorded as kept:
// each start walks it again, and it goes once no fork reads it. Kept is not waiting, so it never counts toward the week's alert.
import { Admission, Definitions, Helpers } from './state.mjs';

// What app_forget holds past this is said loudly (GET /v1/forgotten): only a
// restart deletes, and a sidecar not restarted in a week is to be looked at.
export const FORGET_ALERT_MS = 7 * 24 * 60 * 60 * 1000;

// pi-durable 1.10.0's tables and the columns read here (dist/storage/sqlite/migrations.js, schema version 3).
export const FORGET_SCHEMA = Object.freeze({
  version: 3,
  tables: {
    durable_schema: null, durable_metadata: null,
    record_ids: ['id', 'record_type'],
    conversations: ['id', 'owner_conversation_id', 'owner_task_id', 'record'],
    entries: ['id', 'conversation_id', 'head', 'commit_seq', 'record'],
    tasks: ['id', 'conversation_id', 'kind', 'status', 'abort_requested', 'background', 'record'],
    submissions: ['id', 'conversation_id', 'request_id', 'status', 'record'],
    documents: ['id', 'kind', 'family', 'key_value', 'scope_kind', 'owner_id', 'created_at', 'retired_at', 'record'],
    document_revisions: ['document_id', 'seq', 'kind', 'version', 'content']
  }
});

const IN = 'IN (SELECT value FROM json_each(?))';
const ids = rows => rows.map(row => row.id);

export async function prepareForgetting(db) {
  await db.exec(`CREATE TABLE IF NOT EXISTS app_forget (kind TEXT NOT NULL CHECK (kind IN ('conversation', 'task')),
    id INTEGER NOT NULL, requested_at INTEGER NOT NULL, state TEXT NOT NULL CHECK (state IN ('waiting', 'purged', 'kept')),
    PRIMARY KEY (kind, id)) STRICT`);
}

// Recorded before anything stops: a crash after this still forgets it at the next start.
export async function requestForget(db, id, now) {
  await db.run("INSERT OR IGNORE INTO app_forget (kind, id, requested_at, state) VALUES ('conversation', ?, ?, 'waiting')", id, now);
}

export async function treeOf(db, roots) {
  const conversations = new Set(roots), tasks = new Set();
  for (let frontier = [...roots]; frontier.length;) {
    const list = JSON.stringify(frontier);
    for (const id of ids(await db.all(`SELECT id FROM tasks WHERE conversation_id ${IN}`, list))) tasks.add(id);
    const owned = ids(await db.all(`SELECT id FROM conversations WHERE owner_conversation_id ${IN} OR owner_task_id ${IN}`,
      list, JSON.stringify([...tasks])));
    frontier = owned.filter(id => !conversations.has(id));
    frontier.forEach(id => conversations.add(id));
  }
  return { conversations: [...conversations], tasks: [...tasks] };
}

// The newest entry of each tree conversation a fork outside the tree still reads.
async function readByForks(db, tree) {
  const inTree = new Set(tree), list = JSON.stringify(tree), kept = new Map();
  const forks = await db.all(`SELECT record FROM conversations WHERE json_extract(record, '$.parent.conversationId') ${IN} AND id NOT ${IN}`, list, list);
  for (const { record } of forks) {
    let { parent } = JSON.parse(record), upper = parent.at;
    while (parent && inTree.has(parent.conversationId)) {
      kept.set(parent.conversationId, Math.max(kept.get(parent.conversationId) ?? 0, upper));
      parent = JSON.parse((await db.get('SELECT record FROM conversations WHERE id = ?', parent.conversationId)).record).parent;
      if (parent) upper = Math.min(upper, parent.at);
    }
  }
  return kept;
}

// Every row of every recorded tree, in one transaction, before Harness.open.
// What it deleted stays in app_forget, purged, until keysForgotten; what a fork reads stays, kept.
export async function purgeForgotten(db, now) {
  const roots = ids(await db.all("SELECT id FROM app_forget WHERE kind = 'conversation' AND state IN ('waiting', 'kept')"));
  if (!roots.length) return 0;
  return db.transaction(async tx => {
    const { conversations, tasks } = await treeOf(tx, roots);
    const kept = await readByForks(tx, conversations);
    const c = JSON.stringify(conversations), t = JSON.stringify(tasks);
    const documents = ids(await tx.all(`SELECT id FROM documents WHERE (scope_kind = 'conversation' AND owner_id ${IN}) OR
      (scope_kind = 'task' AND owner_id ${IN})`, c, t));
    const entries = (await tx.all(`SELECT id, conversation_id FROM entries WHERE conversation_id ${IN}`, c))
      .filter(entry => !(entry.id <= kept.get(entry.conversation_id))).map(entry => entry.id);
    const gone = conversations.filter(id => !kept.has(id));
    const rows = JSON.stringify([...documents, ...entries, ...tasks, ...gone,
      ...ids(await tx.all(`SELECT id FROM submissions WHERE conversation_id ${IN}`, c))]);
    await tx.run(`DELETE FROM document_revisions WHERE document_id ${IN}`, JSON.stringify(documents));
    await tx.run(`DELETE FROM documents WHERE id ${IN}`, JSON.stringify(documents));
    await tx.run(`DELETE FROM submissions WHERE conversation_id ${IN}`, c);
    await tx.run(`DELETE FROM tasks WHERE id ${IN}`, t);
    await tx.run(`DELETE FROM entries WHERE id ${IN}`, JSON.stringify(entries));
    await tx.run(`DELETE FROM conversations WHERE id ${IN}`, JSON.stringify(gone));
    await tx.run(`DELETE FROM record_ids WHERE id ${IN}`, rows);
    await tx.run("UPDATE app_forget SET state = 'purged' WHERE kind = 'conversation'");
    await tx.run(`INSERT OR IGNORE INTO app_forget (kind, id, requested_at, state) SELECT 'conversation', value, ?, 'purged' FROM json_each(?)`, now, c);
    await tx.run(`INSERT OR IGNORE INTO app_forget (kind, id, requested_at, state) SELECT 'task', value, ?, 'purged' FROM json_each(?)`, now, t);
    await tx.run(`UPDATE app_forget SET state = 'kept' WHERE kind = 'conversation' AND id ${IN}`, JSON.stringify([...kept.keys()]));
    return conversations.length;
  });
}

// The session documents' keys for a tree: which request made it, its sessions,
// its definition and notes, and the helpers its calls started.
export async function forgetKeys(tx, { conversations, tasks }) {
  const tree = new Set(conversations), calls = new Set(tasks.map(String));
  const admission = await tx.doc(Admission);
  for (const [key, made] of Object.entries(admission.conversations)) if (tree.has(made.id)) delete admission.conversations[key];
  for (const [key, id] of Object.entries(admission.sessions)) if (tree.has(id)) delete admission.sessions[key];
  const definitions = await tx.doc(Definitions);
  for (const id of tree) { delete definitions.conversations[id]; delete definitions.notes?.[id]; }
  const used = new Set(Object.values(definitions.conversations));
  for (const digest of Object.keys(definitions.byDigest)) if (!used.has(digest)) delete definitions.byDigest[digest];
  const helpers = await tx.doc(Helpers);
  for (const [call, id] of Object.entries(helpers.byCall)) if (calls.has(call) || calls.has(String(id))) delete helpers.byCall[call];
}

// After Harness.open: the purged trees' keys go (a kept conversation's too), then their record.
export async function keysForgotten(harness, db, context) {
  const purged = await db.all("SELECT kind, id FROM app_forget WHERE state IN ('purged', 'kept')");
  if (!purged.length) return;
  const of = kind => purged.filter(row => row.kind === kind).map(row => row.id);
  await harness.commit(tx => forgetKeys(tx, { conversations: of('conversation'), tasks: of('task') }), context);
  await db.run("DELETE FROM app_forget WHERE state = 'purged'");
}

// What still waits for a restart, and since when.
export async function forgetting(db) {
  const row = await db.get("SELECT count(*) AS waiting, min(requested_at) AS since FROM app_forget WHERE kind = 'conversation' AND state = 'waiting'");
  return { waiting: row.waiting, ...(row.since === null ? {} : { since: new Date(row.since).toISOString() }) };
}
