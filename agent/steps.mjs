// The agent's checklist (H7), the `steps` capability: update_steps sets the
// steps of the work in hand, and while its run works each frame Rails gets
// carries the newest ones (railsNotifier), which it draws above the reply.
// Nothing is kept for it: the call and its result are the transcript's, as
// any call's, and once the run ends no frame carries steps, so they go. Its
// description is fixed, so the prompt's cached prefix holds.
import { defineExtension, defineTool } from '@earendil-works/pi-durable';

export const STEPS_TOOL = 'update_steps';
const STATUSES = ['pending', 'in_progress', 'done', 'skipped', 'failed'];
const MOST = 12, TITLE = 80;

const tool = defineTool({
  name: STEPS_TOOL,
  description: 'Show the person a short checklist of the work in hand while you do it. Call it with every step each time, ' +
    'when you start work of three or more steps and as each one changes; it goes when you finish. Skip it for quick answers.',
  parameters: { type: 'object', additionalProperties: false, required: ['steps'], properties: {
    steps: { type: 'array', minItems: 1, maxItems: MOST, description: 'Every step, in order.', items: {
      type: 'object', additionalProperties: false, required: ['title', 'status'], properties: {
        title: { type: 'string', maxLength: TITLE, description: 'A few words the person reads, e.g. "Draft the reply".' },
        status: { type: 'string', enum: STATUSES } } } } } },
  callers: ['model'],
  replay: 'safe',
  execute: async () => ({ output: [{ type: 'text', text: 'Steps updated.' }] })
});

export const stepsExtension = () => defineExtension({ name: 'omakase.steps', tools: [tool] });

const step = each => each && typeof each === 'object' && typeof each.title === 'string' && each.title.trim() && STATUSES.includes(each.status)
  ? { title: each.title.trim().slice(0, TITLE), status: each.status } : null;

const newestCall = entries => {
  for (const entry of entries) {
    const calls = (entry.model ?? []).filter(message => message.role === 'assistant' && Array.isArray(message.content))
      .flatMap(message => message.content.filter(block => block.type === 'toolCall' && block.name === STEPS_TOOL));
    if (calls.length) return calls.at(-1);
  }
};
const stepsOf = call => Array.isArray(call.arguments?.steps) ? call.arguments.steps.map(step).filter(Boolean).slice(0, MOST) : null;

// The steps of the newest update_steps call among `entries`, newest first, or null.
export function stepsIn(entries) {
  const call = newestCall(entries);
  return call ? stepsOf(call) : null;
}

// The steps of the newest update_steps call from entry `from` on, read newest first: null when it
// kept none, undefined when there is no call there, so the steps already shown stand. The notifier
// passes only what it has not yet read, so a long run is not read again on every frame.
export async function runSteps(conversation, from, context) {
  let cursor;
  do {
    const page = await conversation.entries({ order: 'descending', ...(from !== undefined ? { minEntryId: from } : {}) }, 64, cursor, context);
    const call = newestCall(page.items);
    if (call) return stepsOf(call)?.length ? stepsOf(call) : null;
    if (from === undefined) return undefined;
    cursor = page.next;
  } while (cursor !== undefined);
  return undefined;
}
