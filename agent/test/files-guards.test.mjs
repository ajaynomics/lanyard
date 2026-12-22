// files.mjs's guards that no test held, each through the function the
// sidecar calls (saveFile, saveHeld, saveText) with a stand-in computer:
// a skill's folder is checked against the computer's skills root, a folder or
// a move the computer refuses saves nothing, a sidecar that can't fetch files
// says so, and another computer keeps a long result by its own write.
import assert from 'node:assert/strict';
import test from 'node:test';
import { saveFile, saveHeld, saveText } from '../files.mjs';

const CALL = { actorId: '1', workspaceId: '2', conversationId: '3', taskId: 7, callId: 'toolu_1', tool: 'mcp__drive__download', arguments: {} };
const SKILL_CALL = { ...CALL, tool: 'read_skill', arguments: { name: 'trip' } };
const DIGEST = 'a'.repeat(64);
const reply = result => JSON.parse(result.output.map(part => part.text).join(''));
const bytes = async () => new Uint8Array([1, 2, 3, 4]);

// A computer whose `refuse(argv)` says which commands fail, noting each run and write.
function computer({ id = 'sprites:as-test-b1-c3', cwd, refuse = () => undefined, write = () => ({ ok: true }) } = {}) {
  const runs = [], writes = [];
  const env = { id, cwd,
    async exec(argv) { runs.push(argv); return refuse(argv) ?? { ok: true, value: { exitCode: 0 } }; },
    async writeFile(path) { writes.push(path); return write(path); },
    async appendFile(path) { writes.push(path); return { ok: true }; },
    async absolutePath(relative) { return { ok: true, value: `${cwd}/${relative}` }; } };
  return { env, runs, writes };
}

test("a skill whose folder is not where skills go is refused before anything is fetched or written", async () => {
  const { env, writes } = computer();
  let fetched = false;
  const result = await saveFile(async () => { fetched = true; return bytes(); }, SKILL_CALL,
    { name: 'trip', folder: '/home/agent/../root/.ssh', file: { digest: DIGEST } }, { env }, {});
  assert.equal(result.isError, true);
  assert.equal(reply(result).note, 'The skill\'s folder was not where skills go, so its files were not saved.');
  assert.equal(fetched, false);
  assert.deepEqual(writes, []);
});

test('a skill on an SSH computer unpacks under its own folder and refuses paths outside it', async () => {
  const { env, runs, writes } = computer({ id: 'ssh:work.example.test', cwd: '/home/jordan/work' });
  const wrong = await saveFile(bytes, SKILL_CALL, { name: 'trip', folder: '/home/agent/skills/trip', file: { digest: DIGEST } }, { env }, {});
  assert.equal(wrong.isError, true);
  assert.equal(reply(wrong).note, 'The skill\'s folder was not where skills go, so its files were not saved.');
  assert.deepEqual(runs, []);
  assert.deepEqual(writes, []);

  const ok = await saveFile(bytes, SKILL_CALL,
    { name: 'trip', location: '/home/jordan/work/skills/trip/SKILL.md', folder: '/home/jordan/work/skills/trip', file: { digest: DIGEST } }, { env }, {});
  assert.notEqual(ok.isError, true);
  assert.equal(reply(ok).folder, '/home/jordan/work/skills/trip');
  assert.equal(reply(ok).location, '/home/jordan/work/skills/trip/SKILL.md');
  assert.ok(runs.some(argv => argv[0] === 'sh' && argv[4] === '/home/jordan/work/skills/trip'));
});

test('a skill on a local computer resolves a relative skills/<name> folder under its cwd', async () => {
  const { env, runs } = computer({ id: 'local:conv-3', cwd: '/var/lib/sidecar/work/3' });
  const ok = await saveFile(bytes, SKILL_CALL,
    { name: 'trip', location: 'skills/trip/SKILL.md', folder: 'skills/trip', file: { digest: DIGEST } }, { env }, {});
  assert.notEqual(ok.isError, true);
  assert.equal(reply(ok).folder, '/var/lib/sidecar/work/3/skills/trip');
  assert.equal(reply(ok).location, '/var/lib/sidecar/work/3/skills/trip/SKILL.md');
  assert.ok(runs.some(argv => argv[0] === 'sh' && argv[4] === '/var/lib/sidecar/work/3/skills/trip'));
});

test('a folder or a move the computer refuses saves nothing, and the partial file goes', async () => {
  const fail = { ok: false, error: { code: 'spawn_error', message: 'made up' } };
  const noFolder = computer({ refuse: argv => argv[0] === 'mkdir' ? fail : undefined });
  const refused = await saveFile(bytes, CALL, { file: { name: 'notes.txt' } }, { env: noFolder.env }, {});
  assert.equal(reply(refused).saved, null);
  assert.equal(reply(refused).note, 'The computer would not take the file.');
  assert.deepEqual(noFolder.writes, []);

  const noMove = computer({ refuse: argv => argv[0] === 'mv' ? { ok: true, value: { exitCode: 1 } } : undefined });
  const unmoved = await saveFile(bytes, CALL, { file: { name: 'notes.txt' } }, { env: noMove.env }, {});
  assert.equal(reply(unmoved).saved, null);
  assert.equal(reply(unmoved).note, 'The computer would not take the file.');
  assert.deepEqual(noMove.runs.at(-1).slice(0, 3), ['rm', '-f', '--']);
});

test('a sidecar with no way to fetch files says so, for a tool\'s file and for a message\'s', async () => {
  const { env } = computer();
  assert.equal(reply(await saveFile(undefined, CALL, { file: { name: 'notes.txt' } }, { env }, {})).note, 'Saving files is not set up here.');
  assert.deepEqual(await saveHeld(undefined, CALL, [{ name: 'a.pdf' }], env, {}),
    [{ name: 'a.pdf', saved: null, note: 'Saving files is not set up here.' }]);
});

test("a long result on another computer is written by its own write, under its folder, or says why it wasn't", async () => {
  const kept = computer({ id: 'ssh:homeserver', cwd: '/home/jordan/work' });
  const saved = await saveText(kept.env, CALL, 'answer.txt', 'long words', {});
  assert.match(saved.path, /^\/home\/jordan\/work\/files\/[0-9a-f]{10}\/answer\.txt$/);
  assert.deepEqual(kept.runs, []);

  const full = computer({ id: 'ssh:homeserver', cwd: '/home/jordan/work', write: () => ({ ok: false, error: { message: 'disk full' } }) });
  assert.deepEqual(await saveText(full.env, CALL, 'answer.txt', 'long words', {}),
    { note: 'The computer would not take it (disk full), so it was not saved.' });
});
