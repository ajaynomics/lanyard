// computers.mjs's guards that no test held, each through the function the
// sidecar calls: what a computer description may say, how the notes file's
// read fails, where a local computer spills output, and that a bad Sprite
// name or a cancelled call runs no bridge and wakes nothing.
import assert from 'node:assert/strict';
import { readdir, rm, stat } from 'node:fs/promises';
import { join } from 'node:path';
import test from 'node:test';
import { deskAction, destroySprite, localEnv, readNotes, screenScript, spriteState, validComputer, wakeSprite } from '../computers.mjs';
import { privateDir } from './processes.mjs';

test('a computer is held only as held: true; held: false is not a description', () => {
  assert.deepEqual(validComputer({ provider: 'local', held: true }), { provider: 'local', held: true });
  assert.equal(validComputer({ provider: 'local', held: false }), undefined);
});

test("an agent's own SSH computer may name the display and port of its screen", () => {
  const ssh = { provider: 'ssh', host: 'homeserver', user: 'jordan', folder: '/home/jordan/work', keyring: 'agent-7' };
  assert.deepEqual(validComputer({ ...ssh, sshScreen: { display: ':2', port: 6082 } }), { ...ssh, sshScreen: { display: ':2', port: 6082 } });
});

// An env whose notes file opens, reads its size and reads its bytes as `steps` say.
const notesEnv = ({ open = 'ok', info = 'ok', read = 'ok', text = 'Be brief.' } = {}) => {
  const failure = what => ({ code: `${what}_failed`, message: `${what} failed` });
  const closed = [];
  const reader = {
    info: async () => info === 'ok' ? { ok: true, value: { size: Buffer.byteLength(text) } } : { ok: false, error: failure('info') },
    read: async () => read === 'ok' ? { ok: true, value: Buffer.from(text) } : { ok: false, error: failure('read') },
    close: async () => { closed.push(true); }
  };
  return {
    closed,
    cwd: '/home/agent',
    openBinaryReader: async path => {
      assert.equal(path, '/home/agent/AGENTS.md');
      if (open === 'ok') return { ok: true, value: reader };
      return { ok: false, error: open === 'missing' ? { code: 'not_found', message: 'no file' } : failure('open') };
    }
  };
};

test("the notes file: none is null, and a failed open, size or read is the env's own error, the file closed", async () => {
  assert.deepEqual(await readNotes(notesEnv()), { bytes: 9, text: 'Be brief.' });
  assert.equal(await readNotes(notesEnv({ open: 'missing' })), null);
  await assert.rejects(readNotes(notesEnv({ open: 'denied' })), { code: 'open_failed' });
  for (const step of ['info', 'read']) {
    const env = notesEnv({ [step]: 'failed' });
    await assert.rejects(readNotes(env), { code: `${step}_failed` });
    assert.deepEqual(env.closed, [true], step);
  }
});

test("a local computer with a shell temp folder makes it, spills output into it, and makes nothing once cancelled", async t => {
  const root = await privateDir('computers-guards-');
  t.after(() => rm(root, { recursive: true, force: true }));
  const shellTmpDir = join(root, 'shell-tmp');
  const env = await localEnv({ root, conversationId: 7, shellTmpDir });
  assert.ok((await stat(shellTmpDir)).isDirectory(), 'made at the start, for the shell');

  const spilled = await env.createTempDir('spill-');
  assert.equal(spilled.ok, true);
  assert.ok(spilled.value.startsWith(`${shellTmpDir}/spill-`), spilled.value);

  const cancelled = await env.createTempDir('late-', { abortSignal: AbortSignal.abort() });
  assert.equal(cancelled.ok, false);
  assert.deepEqual((await readdir(shellTmpDir)).filter(name => name.startsWith('late-')), []);
});

test('a bad Sprite name runs no bridge: every call says invalid_sprite_name', async () => {
  const name = 'Not_A_Sprite';
  for (const [what, call] of [['wake', () => wakeSprite(name)], ['state', () => spriteState(name)], ['destroy', () => destroySprite(name)],
    ['desk', () => deskAction(name, { action: 'screenshot' })], ['script', () => screenScript(name, ['visit.mjs'])]])
    await assert.rejects(call(), { message: 'invalid_sprite_name' }, what);
});

test('a desktop action cancelled before it starts wakes nothing', async () => {
  let woke = false;
  const wake = async () => { woke = true; };
  await assert.rejects(deskAction('fictional-sprite', { action: 'screenshot' }, { wake }, { abortSignal: AbortSignal.abort() }));
  assert.equal(woke, false);
});
