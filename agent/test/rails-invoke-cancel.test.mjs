// A Rails call (agent/extensions.mjs invokeRails) that couldn't reach Rails waits 1, 2, then 4 times invokeRetryMs
// before each retry. Stopped during that wait, it ends then, not after it.
import assert from 'node:assert/strict';
import test from 'node:test';

test('a Rails call stopped while it waits to retry ends at once, and is not sent again', async () => {
  const { agentExtension } = await import('../extensions.mjs');
  let asked = 0;
  const tool = agentExtension({ digest: 'd', tools: [{ name: 'look_up', description: 'x', parameters: { type: 'object', properties: {} } }] }, {
    invoke: async () => { asked++; throw Object.assign(new Error('connect ECONNREFUSED'), { code: 'ECONNREFUSED' }); },
    invokeRetries: 3, invokeRetryMs: 5_000 }).tools[0];
  const controller = new AbortController();
  const started = Date.now();
  setTimeout(() => controller.abort(), 50);

  await assert.rejects(tool.execute({}, { conversationId: 3, taskId: 7, callId: 'toolu_1',
    snapshot: async () => ({ actorId: '1', workspaceId: '2' }) }, { abortSignal: controller.signal }));
  assert.ok(Date.now() - started < 1_000, `took ${Date.now() - started} ms; the first pause is 5 s`);
  assert.equal(asked, 1, 'asked once, before the pause; never after the stop');
});
