import assert from 'node:assert/strict';
import test from 'node:test';
import { chmod, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { webFetchExtension } from '../web-fetch.mjs';
import { GOOGLE_AI_ULTRA_PROVIDER } from '../google-ai-ultra-subscription.mjs';
import { visitWebsite } from '../browser.mjs';
import { spriteState } from '../computers.mjs';
import { privateDir } from './processes.mjs';

const CANARY = 'CANARY_URL_SECRET_91';

test('webFetchExtension logs the whole error when Gemini url_context throws before falling back to HTTP', async () => {
  const logs = [];
  let calls = 0;
  const extension = webFetchExtension({
    credential: async () => ({ key: 'tok' }),
    reserve: async () => ({ allowed: true }),
    lookup: async () => [{ address: '93.184.216.34', family: 4 }],
    fetch: async url => {
      calls++;
      if (calls === 1) throw Object.assign(new Error(`boom https://generativelanguage.googleapis.com/?key=${CANARY}`), { code: 'ECONNRESET' });
      assert.equal(url, 'https://example.test/page');
      return new Response('<html><body><p>Fallback page</p></body></html>', {
        status: 200, headers: { 'content-type': 'text/html' }
      });
    },
    log: line => logs.push(String(line))
  });
  const tool = extension.tools.find(t => t.name === 'web_fetch');
  const api = { conversationId: 1, agent: async () => ({ model: { provider: GOOGLE_AI_ULTRA_PROVIDER, modelId: 'gemini-4-neon' } }) };
  const result = await tool.execute({ url: 'https://example.test/page' }, api, ctx);
  assert.equal(result.isError, undefined);
  assert.match(result.output[0].text, /Fallback page/);
  assert.ok(logs.some(line => line.includes(`key=${CANARY}`)), `expected the whole error logged, got ${JSON.stringify(logs)}`);
});

test('browser.mjs distinguishes headless dump-dom failure from an empty page and logs the whole error', async t => {
  const errors = [];
  t.mock.method(console, 'error', line => errors.push(String(line)));

  const png = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    'base64'
  );
  const envWithDump = dumpResult => ({
    id: 'local',
    cwd: '/tmp',
    async createDir() { return { ok: true }; },
    async exec(cmd, opts) {
      if (cmd.some(a => String(a).startsWith('--screenshot='))) return { ok: true, value: { exitCode: 0 } };
      if (cmd.includes('--dump-dom')) return dumpResult(opts);
      throw new Error(`unexpected cmd: ${cmd.join(' ')}`);
    },
    async readBinaryFile() {
      return { ok: true, value: new Uint8Array(png) };
    }
  });
  const api = {
    env: envWithDump(() => ({
      ok: false,
      error: Object.assign(new Error(`exec failed https://secret.example/?k=${CANARY}`), { code: 'ETIMEDOUT' })
    }))
  };
  const failed = await visitWebsite.execute({ url: 'https://example.test/fail' }, api, ctx);
  assert.match(failed.output[0].text, /\(could not read page text\)/);
  assert.doesNotMatch(failed.output[0].text, /\(no text found on the page\)/);
  assert.ok(errors.some(line => line.includes(`k=${CANARY}`)), JSON.stringify(errors));

  errors.length = 0;
  const exitNonZero = await visitWebsite.execute(
    { url: 'https://example.test/exit1' },
    { env: envWithDump(() => ({ ok: true, value: { exitCode: 1 } })) },
    ctx
  );
  assert.match(exitNonZero.output[0].text, /\(could not read page text\)/);
  assert.ok(errors.some(line => line.includes('exit 1')), JSON.stringify(errors));

  errors.length = 0;
  const empty = await visitWebsite.execute(
    { url: 'https://example.test/empty' },
    { env: envWithDump(opts => { opts.onOutput('<html><body></body></html>', ctx, { stream: 'stdout' }); return { ok: true, value: { exitCode: 0 } }; }) },
    ctx
  );
  assert.match(empty.output[0].text, /\(no text found on the page\)/);
  assert.equal(errors.length, 0, JSON.stringify(errors));
});

test('spriteState rejects on spawn or exit failure and stays distinct from missing', async () => {
  const logs = [];
  await assert.rejects(
    () => spriteState('sw-test-c1', { execPath: '/nonexistent/node-binary', onLog: line => logs.push(String(line)) }),
    err => err?.code === 'sprite_unavailable'
  );
  assert.ok(logs.some(line => line.includes('ENOENT')), JSON.stringify(logs));

  const dir = await privateDir('loud-sprite-state-');
  const crashBridge = join(dir, 'crash-node');
  await writeFile(crashBridge, `#!/usr/bin/env bash
echo "sprite lookup crashed" >&2
echo "Node.js v24.0.0" >&2
exit 1
`);
  await chmod(crashBridge, 0o700);
  const crashLogs = [];
  await assert.rejects(
    () => spriteState('sw-test-c1', { execPath: crashBridge, onLog: line => crashLogs.push(String(line)) }),
    err => err?.code === 'sprite_unavailable'
  );
  assert.ok(crashLogs.some(line => line.includes('sw-test-c1') && line.includes('code 1')), JSON.stringify(crashLogs));

  const missingBridge = join(dir, 'missing-node');
  await writeFile(missingBridge, `#!/usr/bin/env bash
printf 'missing\\n'
exit 0
`);
  await chmod(missingBridge, 0o700);
  assert.deepEqual(
    await spriteState('sw-test-c1', { execPath: missingBridge }),
    { state: 'missing', image: null, lastActiveAt: null }
  );
});
