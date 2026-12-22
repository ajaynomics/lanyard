// agent/guest/upload.mjs failure logging against a fake DevTools HTTP endpoint on loopback.
import assert from 'node:assert/strict';
import test from 'node:test';
import { createServer } from 'node:http';
import { execFile } from 'node:child_process';
import { mkdir, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { privateDir } from './processes.mjs';

const UPLOAD = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest', 'upload.mjs');

function runUpload({ home, shared, cdp, rawEnv }) {
  return new Promise(resolve => execFile(process.execPath, [UPLOAD, '--shared', shared], {
    env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: cdp, AGENT_UPLOAD: rawEnv }
  }, (error, stdout, stderr) => resolve({
    code: error?.code ?? 0,
    reply: stdout.trim() ? JSON.parse(stdout.trim().split('\n').at(-1)) : null,
    stderr
  })));
}

test('upload.mjs logs invalid AGENT_UPLOAD JSON, non-ENOENT tab-file errors, and non-ENOENT cleanup errors', async t => {
  const root = await privateDir('omakase-upload-err-');
  const shared = join(root, 'shared');
  await mkdir(shared, { recursive: true });
  await writeFile(join(shared, 'doc.txt'), 'secret-file-body');

  const server = createServer((req, res) => {
    if (req.url === '/json/list') {
      return void res.end(JSON.stringify([{ id: 'tab-1', type: 'page', webSocketDebuggerUrl: 'ws://127.0.0.1:1/unused' }]));
    }
    res.writeHead(404).end();
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const cdp = `http://127.0.0.1:${server.address().port}`;
  t.after(() => new Promise(resolve => server.close(resolve)));

  // 1. Invalid JSON in AGENT_UPLOAD
  const badHome = join(root, 'bad-json');
  await mkdir(badHome);
  const bad = await runUpload({ home: badHome, shared, cdp, rawEnv: 'not-json-secret' });
  assert.equal(bad.code, 0);
  assert.deepEqual(bad.reply, { ok: false, error: 'No field or file was given.' });
  assert.match(bad.stderr, /upload: invalid AGENT_UPLOAD \(SyntaxError\)/);
  assert.equal(bad.stderr.includes('not-json-secret'), false);

  // 2. Non-ENOENT error reading .visit-tab (directory instead of file -> EISDIR)
  const dirTabHome = join(root, 'dir-tab');
  await mkdir(join(dirTabHome, '.visit-tab'), { recursive: true });
  const dirTab = await runUpload({
    home: dirTabHome,
    shared,
    cdp,
    rawEnv: JSON.stringify({ field: 'Statement', path: join(shared, 'doc.txt') })
  });
  assert.equal(dirTab.code, 0);
  assert.equal(dirTab.reply?.ok, false);
  assert.match(dirTab.stderr, /upload: failed to read tab file:.*EISDIR/);

  // 3. Non-ENOENT error listing ~/uploads (regular file -> ENOTDIR)
  const badOwnHome = join(root, 'bad-own');
  await mkdir(badOwnHome);
  await writeFile(join(badOwnHome, '.visit-tab'), 'tab-1');
  await writeFile(join(badOwnHome, 'uploads'), 'not-a-dir');
  const badOwn = await runUpload({
    home: badOwnHome,
    shared,
    cdp,
    rawEnv: JSON.stringify({ field: 'Statement', path: join(shared, 'doc.txt') })
  });
  assert.match(badOwn.stderr, /upload: failed to list uploads:.*ENOTDIR/);
});
