// H7: the agent's checklist (update_steps, steps.mjs). Rails switches it on as the `steps` capability. While a run works,
// each frame carries the steps its newest call set, and Rails draws them; once the run ends no frame does, and they go.
// The call and its result are an ordinary part of the transcript, so the model keeps them. Scripted model only.
import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { getCurrentTools } from '@earendil-works/pi-ai/utils/transcript';
import { createRuntime } from '../runtime.mjs';
import { STEPS_TOOL, stepsExtension, stepsIn, runSteps } from '../steps.mjs';
import { railsStandIn, definition, ALL_CAPABILITIES } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const PLAN = [{ title: 'Read the quote', status: 'done' }, { title: 'Draft the reply', status: 'in_progress' }, { title: 'Send it', status: 'pending' }];

test('update_steps takes one to twelve steps, each a title and one of five statuses, from the model alone, and says so', async () => {
  const [tool] = stepsExtension().tools;
  assert.equal(tool.name, STEPS_TOOL);
  assert.equal(STEPS_TOOL, 'update_steps');
  assert.deepEqual(tool.callers, ['model'], 'not from a code mode script');
  const steps = tool.parameters.properties.steps;
  assert.deepEqual([steps.minItems, steps.maxItems], [1, 12]);
  assert.deepEqual(steps.items.properties.status.enum, ['pending', 'in_progress', 'done', 'skipped', 'failed']);
  assert.equal(steps.items.properties.title.maxLength, 80);
  const result = await tool.execute({ steps: PLAN }, {}, ctx);
  assert.deepEqual(result.output, [{ type: 'text', text: 'Steps updated.' }]);
});

test('a run\'s steps are its newest update_steps call\'s; a step without a title or with another status is left out, and twelve at most', () => {
  const said = (id, name, args) => ({ id, kind: 'pi.message', model: [{ role: 'assistant', content: [{ type: 'toolCall', id: `c${id}`, name, arguments: args }] }] });
  // Newest first, as the notifier reads them.
  assert.deepEqual(stepsIn([said(3, 'note', {}), said(2, STEPS_TOOL, { steps: PLAN }), said(1, STEPS_TOOL, { steps: [{ title: 'Old', status: 'done' }] })]), PLAN);
  assert.equal(stepsIn([said(1, 'note', {})]), null);
  assert.deepEqual(stepsIn([said(1, STEPS_TOOL, { steps: [{ title: ' ', status: 'done' }, { title: 'Go', status: 'later' }, { title: 'Ok', status: 'done', extra: 1 }] })]),
    [{ title: 'Ok', status: 'done' }]);
  assert.equal(stepsIn([said(1, STEPS_TOOL, { steps: 'all' })]), null);
  const many = Array.from({ length: 14 }, (_, n) => ({ title: `Step ${n}`, status: 'pending' }));
  assert.equal(stepsIn([said(1, STEPS_TOOL, { steps: many })]).length, 12);
  assert.equal(stepsIn([said(1, STEPS_TOOL, { steps: [{ title: 'x'.repeat(90), status: 'done' }] })])[0].title.length, 80);
});

test('runSteps reads only from the entry it is given, newest first, and says when it found no call there', async () => {
  const said = (id, name, args) => ({ id, kind: 'pi.message', model: [{ role: 'assistant', content: [{ type: 'toolCall', id: `c${id}`, name, arguments: args }] }] });
  const all = [said(1, STEPS_TOOL, { steps: PLAN }), said(2, 'note', {}), said(3, 'note', {}), said(4, STEPS_TOOL, { steps: [{ title: ' ', status: 'done' }] })];
  const asked = [];
  const conversation = { entries: async (query, limit) => {
    asked.push(query);
    return { items: all.filter(entry => entry.id >= (query.minEntryId ?? 0)).reverse().slice(0, limit), next: undefined };
  } };
  assert.deepEqual(await runSteps(conversation, 1, ctx), null, 'the newest call, which kept no step');
  assert.equal(await runSteps(conversation, 2, ctx), null);
  assert.equal(await runSteps(conversation, 5, ctx), undefined, 'nothing new: the steps already shown stand');
  assert.deepEqual(await runSteps({ entries: async () => ({ items: [said(2, 'note', {}), said(1, STEPS_TOOL, { steps: PLAN })] }) }, 1, ctx), PLAN);
  assert.deepEqual(asked.map(query => [query.order, query.minEntryId]), [['descending', 1], ['descending', 2], ['descending', 5]]);
});

test('with the steps capability, frames carry the run\'s steps while it works, never its update_steps line, and none once it ends', async t => {
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  const frames = [], seen = [];
  const cwd = await privateDir('omakase-steps-');
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), limits: { frameIntervalMs: 20 } }, { invoke: rails.invoke,
    authorize: async requested => ({ ...requested, allowed: true, cwd }), frame: async data => { frames.push(data); },
    ...scriptedProvider([
      context => { seen.push(getCurrentTools(context.messages).map(tool => tool.name)); return message(call(STEPS_TOOL, { steps: PLAN }, { id: 'toolu_s' }), { stopReason: 'toolUse' }); },
      async (_, options) => {
        await Promise.race([gate, new Promise(resolve => options.signal.addEventListener('abort', resolve))]);
        return message('Sent.');
      }]) });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sub = await runtime.submit(id, { ...scope, requestId: 'go', content: 'Answer the quote',
    definition: definition({ capabilities: [...ALL_CAPABILITIES, 'steps'] }) });

  await waitFor(async () => frames.some(frame => frame.busy && frame.steps), 5000, 'a working frame with steps', 10);
  release();
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  await waitFor(async () => frames.at(-1)?.busy === false, 5000, 'the last frame', 10);

  assert.ok(seen[0].includes(STEPS_TOOL), 'the model is offered it');
  assert.deepEqual(frames.find(frame => frame.busy && frame.steps).steps, PLAN);
  assert.equal(frames.find(frame => frame.busy && frame.steps).moved, true, 'a checklist update is a move of the run\'s: Rails\' quiet clock starts over');
  assert.ok(frames.every(frame => !frame.tools.some(tool => tool.name === STEPS_TOOL)), 'its call is the checklist, not a tool line');
  assert.equal(frames.at(-1).steps, undefined, 'the run ended: no checklist');
  const { entries } = await runtime.entries(id, scope);
  assert.equal(entries.find(entry => entry.role === 'toolResult').content, 'Steps updated.', 'the model keeps it in its transcript');
});

test('without the steps capability the model is not offered update_steps', async t => {
  const seen = [];
  const cwd = await privateDir('omakase-steps-off-');
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite') }, { invoke: rails.invoke,
    authorize: async requested => ({ ...requested, allowed: true, cwd }),
    ...scriptedProvider([context => { seen.push(getCurrentTools(context.messages).map(tool => tool.name)); return message('Hi.'); }]) });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sub = await runtime.submit(id, { ...scope, requestId: 'go', content: 'Hi', definition: definition() });
  await (await runtime.harness.submission(sub.id, ctx)).wait(ctx);
  assert.equal(seen[0].includes(STEPS_TOOL), false);
});
