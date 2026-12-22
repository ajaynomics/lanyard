import assert from 'node:assert/strict';
import test from 'node:test';
import http from 'node:http';
import { join } from 'node:path';
import { createServer } from '../server.mjs';
import { privateDir } from './processes.mjs';
import { scriptedProvider } from './scripted-provider.mjs';

// GET /v1/conversations/:id/export streams one line at a time. A reader that
// goes away mid-export (Rails' own read timeout on a long history) must end
// the stream: the export's iterator is returned and the handler finishes.
// Before, it waited for a 'drain' a gone reader never gives, for good.

const TOKEN = 'synthetic-sidecar-token-123';
const scope = { actorId: 'alice', workspaceId: 'one' };
const BOUND_MS = 2000;

test('an export whose reader hangs up mid-stream ends its iterator and leaves the server answering', async t => {
  const cwd = await privateDir('omakase-export-hangup-');
  const app = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: TOKEN, railsToken: 'different-rails-token' },
    { ...scriptedProvider([]), authorize: async requested => ({ ...requested, allowed: true, cwd }), invoke: async () => ({ status: 'done', result: {} }) });
  t.after(() => app.close());
  // With no model it would not start (runtime undefined), as context.test.mjs's servers have one.
  assert.deepEqual(app.readiness(), { ready: true });
  const { port } = await app.listen(0);

  // Far more than the socket buffers hold, so the server must wait on the reader.
  let yielded = 0, ended;
  const finished = new Promise(resolve => { ended = resolve; });
  t.mock.method(app.runtime, 'export', async () => (async function* lines() {
    try {
      for (let n = 0; n < 400; n++) { yielded++; yield { n, text: 'x'.repeat(64 * 1024) }; }
    } finally { ended(yielded); }
  })());

  await new Promise((resolve, reject) => {
    const request = http.get({ host: '127.0.0.1', port, path: `/v1/conversations/1/export?actorId=${scope.actorId}&workspaceId=${scope.workspaceId}`,
      headers: { authorization: `Bearer ${TOKEN}` } }, response => {
      assert.equal(response.statusCode, 200);
      response.on('error', () => {});
      response.once('data', () => { request.destroy(); resolve(); });
    });
    request.on('error', error => { if (!request.destroyed) reject(error); });
  });

  let timer;
  const stopped = await Promise.race([finished, new Promise(resolve => { timer = setTimeout(() => resolve('still waiting'), BOUND_MS); })]);
  clearTimeout(timer);
  assert.notEqual(stopped, 'still waiting', `the export's iterator was not ended within ${BOUND_MS} ms of the reader hanging up`);
  assert.ok(stopped < 400, `the export read all ${stopped} lines for a reader that had gone`);

  const up = await fetch(`http://127.0.0.1:${port}/up`, { signal: AbortSignal.timeout(BOUND_MS) });
  assert.equal(up.status, 200);
});
