import assert from 'node:assert/strict';
import test from 'node:test';
import { chmod, mkdir, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { webFetchExtension } from '../web-fetch.mjs';
import { GOOGLE_AI_ULTRA_PROVIDER } from '../google-ai-ultra-subscription.mjs';
import { browserRelay, relayRunner } from '../browser-relay.mjs';
import { agentExtension } from '../extensions.mjs';
import { createRuntime } from '../runtime.mjs';
import { HELPER_INSTRUCTIONS } from '../subagent.mjs';
import { railsStandIn, definition as railsDefinition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

const CANARY_PW = 'SECRET_CANARY_PW_991';
const CANARY_URL = 'https://vault.example/secret?token=CANARY_TOK_77';

// ---- Guarded Class (a): web_fetch credential & browser-relay sign-in catches ----

test('webFetchExtension logs the whole error when credential lookup rejects and falls back cleanly', async () => {
  const logs = [];
  const extension = webFetchExtension({
    credential: async () => { throw Object.assign(new Error(`boom ${CANARY_URL}`), { code: 'ECONNREFUSED' }); },
    lookup: async () => [{ address: '93.184.216.34', family: 4 }],
    fetch: async () => new Response('<html><body><p>Fallback page</p></body></html>', {
      status: 200, headers: { 'content-type': 'text/html' }
    }),
    log: line => logs.push(String(line))
  });
  const tool = extension.tools.find(t => t.name === 'web_fetch');
  const api = { conversationId: 1, agent: async () => ({ model: { provider: GOOGLE_AI_ULTRA_PROVIDER, modelId: 'gemini-4-neon' } }) };
  const result = await tool.execute({ url: 'https://example.test/page' }, api, ctx);
  assert.equal(result.isError, undefined);
  assert.match(result.output[0].text, /Fallback page/);
  assert.ok(logs.some(line => line.includes(`boom ${CANARY_URL}`)), `expected the whole error logged, got ${JSON.stringify(logs)}`);
});

test('browser-relay.mjs logs the whole error on signIn catch and reply parse catch', async () => {
  const dir = await privateDir('loud-relay-');
  const keyringDir = join(dir, 'agents', 'agent-7');
  await mkdir(keyringDir, { recursive: true });
  await writeFile(join(keyringDir, 'known_hosts'), 'pi-env-kali.example.test:2201 ssh-ed25519 AAAA\n');
  await writeFile(join(keyringDir, 'relay_ed25519'), 'PRIVATE\n');
  const scriptDir = await privateDir('loud-relay-ssh-');
  const script = join(scriptDir, 'fake-ssh');
  const modeFile = join(scriptDir, 'mode');
  await writeFile(modeFile, 'normal');
  await writeFile(script, `#!/usr/bin/env node
import { readFileSync } from 'node:fs';
let buf = '';
process.stdin.setEncoding('utf8').on('data', d => {
  buf += d;
  const nl = buf.indexOf('\\n');
  if (nl < 0) return;
  const rest = buf.slice(nl + 1).trim();
  if (!rest) return;
  const cmd = JSON.parse(rest);
  const s = cmd.args[0];
  const mode = readFileSync(${JSON.stringify(modeFile)}, 'utf8').trim();
  const out = (payload, code = 0) => {
    process.stdout.write(payload + '\\n' + JSON.stringify({ jsonrpc: '2.0', method: 'agent/exit', params: { code } }) + '\\n');
    process.exit(0);
  };
  if (s.endsWith('/ready.mjs')) return out(JSON.stringify({ contract: 'kali-browser/1', user: 'browser', uid: 999, devtools: { held: true } }));
  if (s.endsWith('/visit.mjs')) return out(JSON.stringify({ title: 'Login', text: 'Enter credentials', screenshot: 'abc' }));
  if (s.endsWith('/fill.mjs') && mode === 'bad-json') return out('malformed-output ${CANARY_PW}', 0);
  out(JSON.stringify({ ok: true, filled: ['username', 'password'], url: 'https://example.test/login' }));
});
`);
  await chmod(script, 0o700);

  const target = { host: 'kali.example.test', port: 2201, user: 'relay', keyring: 'agent-7', computerUser: 'agent' };
  const logs = [];
  const relay = browserRelay(async () => target, { run: relayRunner({ dir, ssh: script }), log: line => logs.push(String(line)) });
  const api = { conversationId: 42, taskId: 1, callId: 'toolu_1' };
  const PAGE = 'https://example.test/login';
  const CALL = { actorId: '1', workspaceId: '2', conversationId: '42', taskId: 1, callId: 'toolu_1' };
  const STEP = { signIn: 'Example', site: PAGE, sites: [PAGE], step: 'sign_in', screenCheck: 'exact-origin-v1' };

  const visited = await relay.visit.execute({ url: PAGE }, api, {});
  assert.equal(visited.isError, undefined);

  // 1. signIn throws (:179)
  const denied = await relay.fill(
    async () => { throw Object.assign(new Error(`refused ${CANARY_PW}`), { status: 410 }); },
    CALL, STEP, api, {}
  );
  assert.equal(denied.isError, true);
  assert.ok(logs.some(line => line.includes('HTTP 410')), `expected HTTP 410 log, got ${JSON.stringify(logs)}`);

  // 2. fill reply malformed JSON (:188)
  logs.length = 0;
  await writeFile(modeFile, 'bad-json');
  const malformed = await relay.fill(
    async () => ({ site: PAGE, sites: [PAGE], username: 'u', password: CANARY_PW }),
    CALL, STEP, api, {}
  );
  assert.equal(malformed.isError, true);
  assert.ok(logs.some(line => line.includes('SyntaxError')), `expected SyntaxError log, got ${JSON.stringify(logs)}`);
});

// ---- Guarded Class (b): terminal 4xx stops retrying/waiting and fails loud ----

test('extensions.mjs invokeRails logs the whole error on terminal 4xx and never retries', async t => {
  const api = {
    conversationId: 1, taskId: 2, callId: 'c1', now: () => 0,
    snapshot: async () => ({ actorId: 'a', workspaceId: 'w' }),
    commit: async () => {}
  };

  for (const status of [401, 403, 404, 422]) {
    let calls = 0;
    const logs = [];
    t.mock.method(console, 'error', line => logs.push(String(line)));
    const ext = agentExtension({ digest: 'd1', tools: [{ name: 'act', description: 'x', parameters: { type: 'object' } }] }, {
      invoke: async () => { calls++; throw Object.assign(new Error(`rails_callback_failed ${CANARY_PW}`), { status }); },
      invokeRetries: 3, invokeRetryMs: 1
    });
    await assert.rejects(ext.tools[0].execute({}, api, {}), err => err.status === status);
    t.mock.restoreAll();
    assert.equal(calls, 1, `status ${status} must not be retried`);
    assert.ok(logs.some(line => line.includes(`HTTP ${status}`)), `expected HTTP ${status} log, got ${JSON.stringify(logs)}`);
  }
});

test('extensions.mjs callRails stops immediately on terminal 401 during waiting re-ask, while 503 retries without leaking secrets', async t => {
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const wait = async (runtime, sub) => (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
  const until = (fn, ms = 5000, what = 'condition did not hold') => waitFor(fn, ms, what, 10);

  // 1. Terminal 401 on waiting re-ask: stops immediately (2 invoke calls total: waiting + 1 re-ask 401), no wait loop
  {
    const dir = await privateDir('loud-ext-401-');
    let calls = 0;
    const invoke = async call => {
      calls++;
      if (calls === 1) return { status: 'waiting', key: `${call.taskId}:${call.callId}`, expiresAt: new Date(Date.now() + 800).toISOString() };
      throw Object.assign(new Error(`rails_callback_failed ${CANARY_PW}`), { status: 401 });
    };
    const runtime = await createRuntime(
      { storePath: join(dir, 'state.sqlite'), limits: { recheckMs: 30, humanTimeoutMs: 800, invokeRetries: 2, invokeRetryMs: 1 } },
      { ...scriptedProvider([message(call('note', { key: 'k' }), { stopReason: 'toolUse' }), message('done')]), invoke,
        authorize: async req => ({ ...req, allowed: true, cwd: dir }) }
    );
    t.after(() => runtime.close());
    const { id } = await runtime.create({ ...scope, requestId: 'c' });

    const stderrLogs = [];
    t.mock.method(console, 'error', (...args) => { stderrLogs.push(args.map(String).join(' ')); });
    const sub = await runtime.submit(id, { ...scope, requestId: 'go', content: 'go', definition: railsDefinition() });
    const key = await until(async () => (await runtime.snapshot(id, scope)).pendingInputs[0]?.id.replace(/^person:/, ''));
    await runtime.wake(id, { ...scope, key });
    const subResult = await wait(runtime, sub);
    t.mock.restoreAll();

    assert.equal(subResult.status, 'done');
    assert.equal(calls, 2, 'initial waiting + single 401 re-ask only (no retry, no wait loop)');
    assert.ok(stderrLogs.some(line => line.includes('HTTP 401')), `expected HTTP 401 log, got ${JSON.stringify(stderrLogs)}`);
  }

  // 2. Transient 503 on waiting re-ask still retries, recovers, and logs the whole error
  {
    const dir = await privateDir('loud-ext-503-');
    let calls = 0;
    const invoke = async call => {
      calls++;
      if (calls === 1) return { status: 'waiting', key: `${call.taskId}:${call.callId}`, expiresAt: new Date(Date.now() + 800).toISOString() };
      if (calls < 4) throw Object.assign(new Error(`temporarily unavailable ${CANARY_PW}`), { status: 503 });
      return { status: 'done', result: { ok: true }, isError: false };
    };
    const runtime = await createRuntime(
      { storePath: join(dir, 'state.sqlite'), limits: { recheckMs: 30, humanTimeoutMs: 30_000, invokeRetries: 1, invokeRetryMs: 1 } },
      { ...scriptedProvider([message(call('note', { key: 'k' }), { stopReason: 'toolUse' }), message('done')]), invoke,
        authorize: async req => ({ ...req, allowed: true, cwd: dir }) }
    );
    t.after(() => runtime.close());
    const { id } = await runtime.create({ ...scope, requestId: 'c' });

    const stderrLogs = [];
    t.mock.method(console, 'error', (...args) => { stderrLogs.push(args.map(String).join(' ')); });
    const sub = await runtime.submit(id, { ...scope, requestId: 'go', content: 'go', definition: railsDefinition() });
    const key = await until(async () => (await runtime.snapshot(id, scope)).pendingInputs[0]?.id.replace(/^person:/, ''));
    await runtime.wake(id, { ...scope, key });
    const subResult = await wait(runtime, sub);
    t.mock.restoreAll();

    assert.equal(subResult.status, 'done');
    const toolResult = (await runtime.entries(id, scope)).entries.find(e => e.role === 'toolResult').content;
    assert.match(toolResult, /"ok":true/);
    assert.ok(calls >= 4);
    assert.ok(stderrLogs.some(line => line.includes('HTTP 503')), `expected HTTP 503 log, got ${JSON.stringify(stderrLogs)}`);
  }
});

test('subagent.mjs stops immediately on terminal 401 in start and report, logs the whole error via logError, while 503 still retries', async t => {
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const toolUse = (name, args, id) => message(call(name, args, { id }), { stopReason: 'toolUse' });
  const background = (task, id) => toolUse('subagent', { task, background: true }, id);
  const wait = async (runtime, sub) => (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
  const until = (fn, ms = 5000, what = 'condition did not hold') => waitFor(fn, ms, what, 10);

  function routed(scripts) {
    const queues = Object.fromEntries(Object.entries(scripts).map(([k, v]) => [k, [...v]]));
    const answer = context => {
      const text = JSON.stringify(context);
      const key = text.includes(HELPER_INSTRUCTIONS) ? Object.keys(queues).find(k => k !== 'parent' && text.includes(k)) : 'parent';
      const next = queues[key]?.shift();
      if (!next) throw new Error(`no scripted answer for ${key}`);
      return typeof next === 'function' ? next(context) : next;
    };
    return Array.from({ length: 32 }, () => answer);
  }

  // 1. 401 on start -> called once, helper never runs, ends failed(not_recorded), logs helper_start_rejected
  {
    const dir = await privateDir('loud-sub-start-401-');
    const rails = railsStandIn();
    const reported = [];
    let helperCalls = 0, worked = false;
    const runtime = await createRuntime(
      { storePath: join(dir, 'state.sqlite'), limits: { frameIntervalMs: 20, helperRetryMs: 10, helperReportForMs: 200 } },
      { ...scriptedProvider(routed({
          parent: [background('Job 401S.', 'toolu_h'), message('Started.')],
          'Job 401S': [() => { worked = true; return message('Should not run.'); }]
        })),
        invoke: rails.invoke,
        authorize: async req => ({ ...req, allowed: true, cwd: dir }),
        helper: async () => { helperCalls++; throw Object.assign(new Error(`rails_callback_failed ${CANARY_URL}`), { status: 401 }); },
        logError: (line, opts) => reported.push({ line: String(line), category: opts?.category }) }
    );
    t.after(() => runtime.close());
    const { id } = await runtime.create({ ...scope, requestId: 'c' });
    await wait(runtime, await runtime.submit(id, { ...scope, requestId: 'go', content: 'go', definition: railsDefinition() }));
    const outcome = await until(async () => (await runtime.harness.commit(tx => tx.scanTasks({ kind: 'omakase.helper' }, 10), ctx)).items[0]?.state?.outcome);
    assert.equal(outcome.status, 'failed');
    assert.equal(outcome.error.detail.reason, 'not_recorded');
    assert.equal(worked, false);
    assert.equal(helperCalls, 1, 'terminal 401 on start must not retry or attempt final report');
    assert.ok(reported.some(r => r.category === 'helper_start_rejected' && r.line.includes('HTTP 401')), JSON.stringify(reported));
  }

  // 2. 401 on final report -> final report called once, logs helper_report_rejected, task completes immediately
  {
    const dir = await privateDir('loud-sub-report-401-');
    const rails = railsStandIn();
    const reported = [];
    let reportCalls = 0;
    const runtime = await createRuntime(
      { storePath: join(dir, 'state.sqlite'), limits: { frameIntervalMs: 20, helperRetryMs: 10, helperReportForMs: 200 } },
      { ...scriptedProvider(routed({
          parent: [background('Job 401R.', 'toolu_h'), message('Started.')],
          'Job 401R': [message('Done R.')]
        })),
        invoke: rails.invoke,
        authorize: async req => ({ ...req, allowed: true, cwd: dir }),
        helper: async data => {
          if (data.state === 'running') return null;
          reportCalls++;
          throw Object.assign(new Error(`rails_callback_failed ${CANARY_URL}`), { status: 401 });
        },
        logError: (line, opts) => reported.push({ line: String(line), category: opts?.category }) }
    );
    t.after(() => runtime.close());
    const { id } = await runtime.create({ ...scope, requestId: 'c' });
    await wait(runtime, await runtime.submit(id, { ...scope, requestId: 'go', content: 'go', definition: railsDefinition() }));
    const outcome = await until(async () => (await runtime.harness.commit(tx => tx.scanTasks({ kind: 'omakase.helper' }, 10), ctx)).items[0]?.state?.outcome);
    assert.equal(outcome.status, 'completed');
    assert.equal(reportCalls, 1, 'terminal 401 on final report must not retry');
    assert.ok(reported.some(r => r.category === 'helper_report_rejected' && r.line.includes('HTTP 401')), JSON.stringify(reported));
  }

  // 3. Transient 503 on start still retries and eventually completes
  {
    const dir = await privateDir('loud-sub-start-503-');
    const rails = railsStandIn();
    let starts = 0, ended = [];
    const runtime = await createRuntime(
      { storePath: join(dir, 'state.sqlite'), limits: { frameIntervalMs: 20, helperRetryMs: 10, helperReportForMs: 2000 } },
      { ...scriptedProvider(routed({
          parent: [background('Job 503S.', 'toolu_h'), message('Started.')],
          'Job 503S': [message('Done 503.')]
        })),
        invoke: rails.invoke,
        authorize: async req => ({ ...req, allowed: true, cwd: dir }),
        helper: async data => {
          if (data.state === 'running') {
            starts++;
            if (starts < 3) throw Object.assign(new Error('rails restarting'), { status: 503 });
            return null;
          }
          ended.push(data.state);
          return null;
        } }
    );
    t.after(() => runtime.close());
    const { id } = await runtime.create({ ...scope, requestId: 'c' });
    await wait(runtime, await runtime.submit(id, { ...scope, requestId: 'go', content: 'go', definition: railsDefinition() }));
    await until(async () => ended.length === 1);
    assert.equal(starts, 3);
    assert.deepEqual(ended, ['done']);
  }
});
