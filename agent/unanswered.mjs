// A reply that would end the turn too early gets one model-only note the
// thread never shows. One that ends with only its thinking (no words, no tool
// calls) is told to answer: seen live, a first message on a small model at high
// thinking ended after one thought. The first reply after a summary made
// mid-work is told to carry on: the newest words the model reads are then the
// summary, not the person's request, and it may answer with where things stand.
// That note comes only once the turn has ended, and a model may make another
// call or two first, so the summary itself says to carry on, in every request
// (the same words each time, so the cached prefix holds).
import { defineExtension, hook, GenerationTask, CompactionEntry, ToolResultEntry, UserEntry } from '@earendil-works/pi-durable';
import { MessageEntry } from './state.mjs';

export const NUDGE = 'Your last turn ended without any words. Answer the message above now, in words.';
export const RESUME = 'Your context was just summarised; the summary is at the top. If the work is not finished, carry on with its next steps now, without waiting for the person. If it is finished, say so in one short sentence.';
export const CARRY_ON = 'This summary stands in for the earlier messages; it is not a new message from the person. If you were partway through work, carry on with it, without stopping to report where things stand.';
// Durable's summary message starts so (pi.compaction).
const SUMMARY = 'The conversation history before this point was compacted into the following summary:';
const summary = message => message.role === 'user' && Array.isArray(message.content) &&
  message.content[0]?.type === 'text' && message.content[0].text.startsWith(SUMMARY);

const said = message => message.content.some(block => block.type === 'toolCall' || (block.type === 'text' && block.text.trim()));
const noted = (entry, text) => UserEntry.is(entry) && entry.model?.length === 1 &&
  entry.model[0].role === 'user' && entry.model[0].content === text;
// Both notes are the agent's own, not the person's turn.
export const isNudge = entry => noted(entry, NUDGE) || noted(entry, RESUME);
// What the model reads as the conversation: not system entries, nor the failed reply an overflow leaves.
const read = entry => entry.model?.some(message => message.role !== 'system' &&
  !(message.role === 'assistant' && ['error', 'aborted'].includes(message.stopReason)));

export const unanswered = () => defineExtension({ name: 'omakase.unanswered', hooks: [hook(GenerationTask, {
  beforeRequest: request => ({ messages: request.messages.map(message => summary(message)
    ? { ...message, content: [...message.content, { type: 'text', text: CARRY_ON }] } : message) }),
  onYield: async (answer, api, ctx) => {
    const { items } = await api.entries({ order: 'descending' }, 16, undefined, ctx);
    // Mid-work: tool results came just before the summary. Once the note is placed it is the newest, so once a summary.
    const [newest, before] = items.filter(read);
    if (CompactionEntry.is(newest) && ToolResultEntry.is(before)) return { kind: 'continue', continue: RESUME };
    if (answer.stopReason !== 'stop' || said(answer)) return undefined;
    // Her own alarm's or routine's run may end in no words (quietOk, from Rails): no note asks her for some.
    if (items.find(entry => MessageEntry.is(entry))?.data?.quietOk === true) return undefined;
    // Once: an answer to the nudge itself stands, words or not.
    return items[0] && noted(items[0], NUDGE) ? undefined : { kind: 'continue', continue: NUDGE };
  }
})] });
