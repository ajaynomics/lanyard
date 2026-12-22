import assert from 'node:assert/strict';
import test from 'node:test';
import { execFile } from 'node:child_process';
import { DatabaseSync } from 'node:sqlite';
import { mkdir, mkdtemp, readFile, readdir, writeFile, access, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import * as store from '../store.mjs';
import { BACKGROUND_CONTEXT as ctx, createRuntime } from '../runtime.mjs';
import { ownStore } from '../ownership.mjs';
import { App } from '../state.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir, launch, client, eventually } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

const cli = new URL('../store.mjs', import.meta.url).pathname;
// A real child process with no inherited environment: no provider key, no tokens.
function run(...args) {
  return new Promise(resolve => execFile(process.execPath, ['--no-warnings', cli, ...args], { env: { PATH: '/usr/bin:/bin' } },
    (error, stdout, stderr) => resolve({ code: error ? error.code : 0, out: JSON.parse((stdout || stderr).trim().split('\n').at(-1)) })));
}
const scope = { actorId: 'alice', workspaceId: 'one' };
const question = message(call('ask', { question: 'Keep?' }), { stopReason: 'toolUse' });
const deps = (cwd, responses, rails = railsStandIn()) => ({ ...scriptedProvider(responses),
  authorize: async requested => ({ ...requested, allowed: true, cwd }), invoke: rails.invoke });

test('store CLI imports no provider, harness or extension module', async () => {
  for (const file of ['../store.mjs', '../ownership.mjs']) {
    const source = await readFile(new URL(file, import.meta.url), 'utf8');
    const imports = [...source.matchAll(/^import .* from '([^']+)'/gm)].map(m => m[1]);
    assert.ok(imports.every(name => name.startsWith('node:') || name === './ownership.mjs'), `${file}: ${imports}`);
  }
});

test('A26 snapshot a running sidecar\'s store and restore it into a fresh store; restored pending question resumes', async t => {
  const cwd = await privateDir('omakase-store-');
  const storePath = join(cwd, 'state.sqlite');
  const runtime = await createRuntime({ storePath }, deps(cwd, [question]));
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sub = await runtime.submit(id, { ...scope, requestId: 'ask', content: 'ask', definition: definition() });
  const pending = r => waitFor(async () => (await r.snapshot(id, scope)).pendingInputs[0], 5000, 'pending input did not appear', 10);
  const asked = await pending(runtime);
  assert.ok(asked);

  // Taken while the sidecar owns the store and its run waits on the question.
  const snapshotPath = join(cwd, 'backup.sqlite');
  const made = await run('snapshot', storePath, snapshotPath);
  await runtime.close();
  assert.equal(made.code, 0);
  assert.equal(made.out.category, 'snapshot_complete');
  const manifest = JSON.parse(await readFile(`${snapshotPath}.manifest.json`, 'utf8'));
  assert.equal(manifest.integrity, 'ok');
  assert.equal(manifest.sha256, made.out.sha256);
  assert.deepEqual(await run('snapshot', storePath, snapshotPath), { code: 1, out: { category: 'snapshot_exists' } });

  // Restore refuses an existing store, then succeeds into a fresh path.
  assert.deepEqual(await run('restore', snapshotPath, storePath), { code: 1, out: { category: 'store_exists' } });
  const restoredPath = join(cwd, 'restored', 'state.sqlite');
  const restored = await run('restore', snapshotPath, restoredPath);
  assert.equal(restored.code, 0);
  assert.equal(restored.out.sha256, manifest.sha256);

  const rails = railsStandIn();
  const reopened = await createRuntime({ storePath: restoredPath }, deps(cwd, [message('kept')], rails));
  t.after(() => reopened.close());
  const after = await pending(reopened);
  assert.equal(after.id, asked.id);
  // Restore into a store the restored sidecar now owns is refused.
  assert.deepEqual(await run('restore', snapshotPath, restoredPath), { code: 1, out: { category: 'store_already_owned' } });
  const key = asked.id.replace(/^person:/, '');
  rails.decide(key, { selections: ['yes'] });
  await reopened.wake(id, { ...scope, key });
  assert.equal((await (await reopened.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  assert.equal((await reopened.harness.snapshot(App, id, ctx)).requests[asked.id], undefined);
});

test('the sidecar keeps answering while its store is snapshotted: mid-turn, as the person answers, and after', async t => {
  const cwd = await privateDir('omakase-store-online-');
  const storePath = join(cwd, 'state.sqlite');
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath }, deps(cwd, [question, message('kept'), message('again')], rails));
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const turn = async (requestId, content) => (await runtime.submit(id, { ...scope, requestId, content, definition: definition() })).id;
  const done = async submission => (await (await runtime.harness.submission(submission, ctx)).wait(ctx)).status;
  const sub = await turn('ask', 'ask');
  const asked = await waitFor(async () => (await runtime.snapshot(id, scope)).pendingInputs[0], 5000, 'pending input did not appear', 10);

  const snapshotPath = join(cwd, 'backup.sqlite');
  const answered = async () => {
  const key = asked.id.replace(/^person:/, '');
    rails.decide(key, { selections: ['yes'] });
    await runtime.wake(id, { ...scope, key });
    return done(sub);
  };
  const [made, status] = await Promise.all([run('snapshot', storePath, snapshotPath), answered()]);
  assert.deepEqual([made.code, made.out.category], [0, 'snapshot_complete']);
  assert.equal(status, 'done');
  assert.equal(await done(await turn('next', 'and again')), 'done');
  assert.deepEqual((await runtime.entries(id, scope)).entries.filter(entry => entry.role === 'assistant').map(entry => entry.content).slice(-2), ['kept', 'again']);
  assert.equal(JSON.parse(await readFile(`${snapshotPath}.manifest.json`, 'utf8')).sha256, made.out.sha256);
});

test('a store left by a killed sidecar, its last writes only in the WAL, is snapshotted with them and restores', async t => {
  const cwd = await privateDir('omakase-store-killed-');
  const config = { cwd, storePath: join(cwd, 'state.sqlite'), sidecarToken: 'side-token-'.padEnd(40, 'x'), railsToken: 'rails-token-'.padEnd(40, 'x'), responses: [question] };
  const sidecar = await launch(config, cwd); t.after(() => sidecar.stop());
  const api = client(sidecar, config);
  const { body: { id } } = await api('/v1/conversations', { requestId: 'create' });
  await api(`/v1/conversations/${id}/submissions`, { requestId: 'ask', content: 'ask', definition: definition() });
  const asked = await eventually(async () => (await api(`/v1/conversations/${id}?actorId=alice&workspaceId=one`)).body.pendingInputs?.[0]);
  await sidecar.stop('SIGKILL');
  const dbBefore = await readFile(config.storePath);
  const walBefore = await readFile(`${config.storePath}-wal`);
  assert.ok(walBefore.length > 0, 'the killed sidecar left committed frames in its WAL');

  const snapshotPath = join(cwd, 'backup.sqlite');
  const made = await run('snapshot', config.storePath, snapshotPath);
  assert.deepEqual([made.code, made.out.category], [0, 'snapshot_complete']);
  const dbAfter = await readFile(config.storePath);
  const walAfter = await readFile(`${config.storePath}-wal`);
  assert.equal(Buffer.compare(dbAfter, dbBefore), 0, 'read-only snapshot leaves the source store bytes unchanged');
  assert.equal(Buffer.compare(walAfter, walBefore), 0, 'read-only snapshot leaves the source -wal file unchanged');
  const restoredPath = join(cwd, 'restored', 'state.sqlite');
  assert.equal((await run('restore', snapshotPath, restoredPath)).code, 0);
  const reopened = await createRuntime({ storePath: restoredPath }, deps(cwd, []));
  t.after(() => reopened.close());
  assert.equal((await reopened.snapshot(id, scope)).pendingInputs[0]?.id, asked.id);
});

test('restore refuses a tampered snapshot, a missing manifest and a non-store file', async () => {
  const cwd = await privateDir('omakase-store-bad-');
  const storePath = join(cwd, 'state.sqlite');
  const runtime = await createRuntime({ storePath }, deps(cwd, []));
  await runtime.create({ ...scope, requestId: 'create' });
  await runtime.close();
  const snapshotPath = join(cwd, 'backup.sqlite');
  assert.equal((await run('snapshot', storePath, snapshotPath)).code, 0);
  const bytes = await readFile(snapshotPath);
  bytes[bytes.length - 100] ^= 0xff;
  await writeFile(snapshotPath, bytes);
  assert.deepEqual(await run('restore', snapshotPath, join(cwd, 'a.sqlite')), { code: 1, out: { category: 'snapshot_digest_mismatch' } });
  await assert.rejects(access(join(cwd, 'a.sqlite')));
  await writeFile(join(cwd, 'loose.sqlite'), 'not sqlite');
  assert.deepEqual(await run('restore', join(cwd, 'loose.sqlite'), join(cwd, 'b.sqlite')), { code: 1, out: { category: 'manifest_missing' } });
  assert.deepEqual(await run('snapshot', join(cwd, 'absent.sqlite'), join(cwd, 'c.sqlite')), { code: 1, out: { category: 'store_missing' } });
  assert.deepEqual(await run('bogus'), { code: 64, out: { category: 'usage' } });
});

test('ownStore propagates non-lock SQLite errors and maps only lock contention to store_already_owned', async t => {
  const cwd = await privateDir('omakase-ownership-');
  const storePath = join(cwd, 'state.sqlite');
  await writeFile(`${storePath}.owner.sqlite`, 'not a sqlite database');

  await assert.rejects(ownStore(storePath), error =>
    error.message !== 'store_already_owned' && error.code === 'ERR_SQLITE_ERROR' && error.errcode === 26);
  await assert.rejects(createRuntime({ storePath }, deps(cwd, [])), error => error.message === 'storage_unavailable');
  const snapshotPath = join(cwd, 'backup.sqlite');
  await writeFile(`${snapshotPath}.manifest.json`, JSON.stringify({ version: 1, sha256: '0'.repeat(64) }));
  assert.deepEqual(await run('restore', snapshotPath, storePath),
    { code: 1, out: { category: 'store_operation_failed' } });

  const livePath = join(cwd, 'live.sqlite');
  const held = await ownStore(livePath);
  t.after(() => held.release());
  await assert.rejects(ownStore(livePath), error =>
    error.message === 'store_already_owned' && error.cause?.code === 'ERR_SQLITE_ERROR' &&
      (error.cause?.errcode & 0xff) === 5);
});

test('snapshotStore fails loudly when exists hits a non-ENOENT error', async () => {
  const cwd = await privateDir('omakase-store-exists-');
  const notADir = join(cwd, 'not-a-dir');
  await writeFile(notADir, 'x');
  const blocked = join(notADir, 'state.sqlite');
  const snapshotPath = join(cwd, 'backup.sqlite');

  await assert.rejects(store.snapshotStore(blocked, snapshotPath), error => error.code === 'ENOTDIR');
  assert.deepEqual(await run('snapshot', blocked, snapshotPath), { code: 1, out: { category: 'store_operation_failed' } });
});

test('restoreStore fails loudly on corrupt JSON or unreadable manifest', async () => {
  const cwd = await privateDir('omakase-store-manifest-');
  const badJson = join(cwd, 'bad-json.sqlite');
  await writeFile(badJson, 'snapshot');
  await writeFile(`${badJson}.manifest.json`, '{broken');
  await assert.rejects(store.restoreStore(badJson, join(cwd, 'a.sqlite')), error => error.message === 'manifest_invalid');
  assert.deepEqual(await run('restore', badJson, join(cwd, 'a.sqlite')), { code: 1, out: { category: 'manifest_invalid' } });

  const nullJson = join(cwd, 'null-json.sqlite');
  await writeFile(nullJson, 'snapshot');
  await writeFile(`${nullJson}.manifest.json`, 'null');
  await assert.rejects(store.restoreStore(nullJson, join(cwd, 'b.sqlite')), error => error.message === 'manifest_invalid');

  const dirManifest = join(cwd, 'dir-manifest.sqlite');
  await writeFile(dirManifest, 'snapshot');
  await mkdir(`${dirManifest}.manifest.json`);
  await assert.rejects(store.restoreStore(dirManifest, join(cwd, 'c.sqlite')), error => error.code === 'EISDIR');
  assert.deepEqual(await run('restore', dirManifest, join(cwd, 'c.sqlite')), { code: 1, out: { category: 'store_operation_failed' } });
});

test('snapshot fails loudly with store_busy when a held exclusive write lock outlasts busyTimeoutMs', async t => {
  const cwd = await privateDir('omakase-store-busy-');
  const storePath = join(cwd, 'state.sqlite');
  const runtime = await createRuntime({ storePath }, deps(cwd, []));
  await runtime.create({ ...scope, requestId: 'create' });
  await runtime.close();

  const writer = new DatabaseSync(storePath);
  t.after(() => writer.close());
  writer.exec('PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE; CREATE TABLE busy_probe (id INTEGER PRIMARY KEY); INSERT INTO busy_probe VALUES (1);');

  assert.equal(store.SNAPSHOT_BUSY_TIMEOUT_MS, 5000);
  const errors = [];
  const snapshotPath = join(cwd, 'backup.sqlite');
  let caught;
  const startedAt = performance.now();
  try {
    await store.snapshotStore(storePath, snapshotPath, { busyTimeoutMs: 0, logError: line => errors.push(String(line)) });
  } catch (error) {
    caught = error;
  }
  const elapsedMs = performance.now() - startedAt;
  assert.ok(caught, 'snapshot must reject when the write lock outlasts the busy timeout');
  assert.ok(elapsedMs < 1000, `busyTimeoutMs: 0 must fail immediately, not wait the default 5s (took ${Math.round(elapsedMs)}ms)`);
  assert.equal(caught.message, 'store_busy');
  assert.equal(store.errorCategory(caught), 'store_busy');
  assert.equal(errors.length, 1, `expected one loud error log, got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /^agent-store: ERROR:.*0ms.*SQLite lock/i);
  await assert.rejects(access(snapshotPath));
  await assert.rejects(access(`${snapshotPath}.manifest.json`));
  assert.deepEqual((await readdir(cwd)).filter(name => name.endsWith('.tmp')), [], 'no temporary snapshot file left behind');
});

test('the store caps its WAL at 64 MB once a concurrent reader closes and autocheckpoint runs', async t => {
  const WAL_CAP = 67108864;
  const cwd = await privateDir('omakase-store-wal-cap-');
  const storePath = join(cwd, 'state.sqlite');
  const runtime = await createRuntime({ storePath }, deps(cwd, []));
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });

  // A read-only connection (as backup's VACUUM INTO holds) pins the WAL while commits land.
  const reader = new DatabaseSync(storePath, { readOnly: true });
  let readerOpen = true;
  const closeReader = () => {
    if (!readerOpen) return;
    readerOpen = false;
    try { reader.exec('COMMIT'); } finally { reader.close(); }
  };
  t.after(closeReader);
  reader.exec('BEGIN');
  reader.prepare('SELECT count(*) FROM sqlite_master').get();

  const payload = 'x'.repeat(1024 * 1024);
  const write = async (prefix, n) => {
    for (let i = 0; i < n; i++) {
      await runtime.harness.commit(async tx => {
        (await tx.doc(App, id)).requests.walPad = `${prefix}-${i}-${payload}`;
      }, ctx);
    }
  };
  // Push the WAL past the 64 MB cap while the reader holds its snapshot.
  await write('peak', 70);
  const peakWal = (await stat(`${storePath}-wal`)).size;
  assert.ok(peakWal > WAL_CAP, `expected held reader to push WAL past 64 MB, got ${peakWal}`);

  // Once the reader closes, subsequent writes past wal_autocheckpoint (1000 pages ~ 4 MB) must shrink the WAL back to the cap.
  closeReader();
  await write('after', 6);
  const afterWal = (await stat(`${storePath}-wal`)).size;
  assert.ok(afterWal <= WAL_CAP, `expected WAL to shrink to <= ${WAL_CAP} bytes after reader closed and autocheckpoint ran, got ${afterWal}`);
});
