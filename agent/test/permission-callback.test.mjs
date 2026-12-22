// The access check before a tool call (checkPermission) is a Rails callback.
// When the callback fails, the call stays blocked, the model reads why, and
// the failure reaches GlitchTip once through the sidecar's error reporter
// (createErrorReporter: logError with a category). A policy's no is not a
// failure and reports nothing. Scripted model and local fixtures only.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { obj } from '@earendil-works/pi-schema';
import { defineExtension, defineTool } from '@earendil-works/pi-durable';
import { createRuntime } from '../runtime.mjs';
import { railsCallbacks } from '../server.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const CATEGORY = 'permission_check_failed';

// The tool's check fails as `check` says; every check before it (create, the send, the model request) is allowed.
async function blockedCall(t, check) {
  const cwd = await privateDir('omakase-permission-');
  const ran = [], reports = [];
  let armed = false;
  const tools = defineExtension({ name: 'fixture.permission', tools: [defineTool({ name: 'fx_one', description: 'fx_one',
    parameters: obj({}), replay: 'safe', execute: async () => { ran.push('fx_one'); return { output: [{ type: 'text', text: 'ok' }] }; } })] });
  const provider = scriptedProvider([() => { armed = true; return message(call('fx_one', {}), { stopReason: 'toolUse' }); }, message('done')]);
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite') }, { ...provider,
    authorize: async (requested, signal) => armed && requested.tool ? check(requested, signal, cwd) : { ...requested, allowed: true, cwd },
    invoke: async () => ({ status: 'done', result: {} }), extensions: [tools],
    logError: (line, { category } = {}) => { if (category === CATEGORY) reports.push(line); } });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sent = await runtime.submit(id, { ...scope, requestId: 'go', content: 'go' });
  await (await runtime.harness.submission(sent.id, ctx)).wait(ctx);
  const result = (await runtime.entries(id, scope)).entries.find(e => e.role === 'toolResult' && e.toolName === 'fx_one');
  assert.deepEqual(ran, [], 'a failed check never runs the tool');
  return { content: result.content, reports };
}

const callbacks = (fetch, callbackMs) => railsCallbacks({ railsUrl: 'http://rails.example.test', railsToken: 'rails-token', callbackMs }, fetch);

test('a callback Rails answers 503 blocks the call with that status, reported once', async t => {
  const { authorize } = callbacks(async () => new Response(null, { status: 503 }));
  const { content, reports } = await blockedCall(t, authorize);

  assert.match(content, /Tool call blocked: rails_callback_failed: HTTP 503/);
  assert.equal(reports.length, 1);
  assert.match(reports[0], /HTTP 503/);
});

test('a callback that times out blocks the call and says it timed out', async t => {
  const { authorize } = callbacks((url, { signal }) => new Promise((_, reject) => signal.addEventListener('abort', () => reject(signal.reason))), 50);
  const { content, reports } = await blockedCall(t, authorize);

  assert.match(content, /Tool call blocked: rails_callback_failed: timed out after 50 ms/);
  assert.equal(reports.length, 1);
});

test("a policy's no is still access_denied, a pause is a pause, and Rails' 403 is still blocked; none is reported", async t => {
  const denied = await blockedCall(t, async () => ({ allowed: false }));
  assert.match(denied.content, /Tool call blocked: access_denied/);
  assert.equal(denied.reports.length, 0);

  const paused = await blockedCall(t, async () => ({ allowed: false, paused: true }));
  assert.match(paused.content, /Tool call blocked: paused_by_owner/);
  assert.equal(paused.reports.length, 0);

  // As continueAfterStop is quiet on a 403 (advanced.test.mjs).
  const refused = await blockedCall(t, callbacks(async () => new Response(null, { status: 403 })).authorize);
  assert.match(refused.content, /Tool call blocked: rails_callback_failed: HTTP 403/);
  assert.equal(refused.reports.length, 0);
});

test('a callback that cannot reach Rails names the cause, keeping its kind; the caller\'s own abort stays its own', async () => {
  const unreachable = Object.assign(new TypeError('fetch failed'), { cause: Object.assign(new Error('connect ECONNREFUSED'), { code: 'ECONNREFUSED' }) });
  await assert.rejects(callbacks(async () => { throw unreachable; }).frame({ conversationId: '1' }),
    error => error.message === 'rails_callback_failed: Error: connect ECONNREFUSED (ECONNREFUSED)' && error.name === 'TypeError' && error.cause === unreachable);

  const stop = new AbortController(), reason = new Error('stopped');
  stop.abort(reason);
  await assert.rejects(callbacks((url, { signal }) => Promise.reject(signal.reason)).signIn({}, stop.signal), error => error === reason);
});
