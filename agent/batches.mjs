import { defineExtension, hook, GenerationTask } from '@earendil-works/pi-durable';

// Messages that piled up while the agent worked go in at one boundary (the
// harness takes every waiting steer at a step's end, and every waiting
// message when a turn would end), and the first of them says how many there
// are and from whom, so the model reads them as one batch rather than
// answering each as if it were the only one (#85).
//
// The words are for the model alone, added to each request rather than
// stored: the thread keeps each message as it was sent. A boundary places its
// messages with one timestamp, so consecutive user messages sharing one are a
// batch, and the same history always gets the same words: the cached prefix
// holds from one request to the next.

// Rails marks a channel's message "[<channel> from <sender>." (Conversation.received);
// the person's own words carry no such mark.
export const CHANNEL = /^\[([A-Z][A-Za-z]*(?: [A-Za-z]+){0,2}) from /;
const PERSON = 'from the person you work for';

const textOf = content => typeof content === 'string' ? content : (content.find(block => block.type === 'text')?.text ?? '');

// The time a message was placed, as every Rails stamp gives it in brackets
// (Conversation.stamp): "02:20Z". The model reads it as the time now.
export const utcClock = at => `${new Date(at).toISOString().slice(11, 16)}Z`;

// Its time is the batch's own timestamp, never the request's, so the same
// history gets the same words.
export function batchHeader(messages) {
  const counts = new Map([[PERSON, 0]]);
  for (const { content } of messages) {
    const channel = textOf(content).match(CHANNEL)?.[1] ?? PERSON;
    counts.set(channel, (counts.get(channel) ?? 0) + 1);
  }
  const parts = [...counts].filter(([, count]) => count > 0).map(([from, count]) => `${count} ${from}`);
  const at = messages[0]?.timestamp;
  return `[${messages.length} new messages, in order: ${parts.join(', ')}.${Number.isFinite(at) ? ` Now ${utcClock(at)}.` : ''}]`;
}

const headed = (message, header) => ({ ...message, content: typeof message.content === 'string'
  ? `${header}\n\n${message.content}` : [{ type: 'text', text: header }, ...message.content] });

// The waiting note (waiting.mjs) is the app's own, not a message that came in.
// Written with its moment's timestamp, it may share one with a batch or another
// note: it is never counted or headed, so it still starts "[Waiting".
const WAITING = '[Waiting in your inbox:';
const waiting = message => textOf(message.content).startsWith(WAITING);

export function withBatchHeaders(messages) {
  const result = [...messages];
  for (let start = 0; start < result.length;) {
    let end = start + 1;
    if (result[start].role === 'user')
      while (end < result.length && result[end].role === 'user' && result[end].timestamp === result[start].timestamp) end++;
    const batch = result.slice(start, end).filter(message => !waiting(message));
    if (batch.length > 1) result[result.indexOf(batch[0], start)] = headed(batch[0], batchHeader(batch));
    start = end;
  }
  return result;
}

export const batchesExtension = () => defineExtension({ name: 'omakase.batches', hooks: [hook(GenerationTask, {
  beforeRequest: request => ({ messages: withBatchHeaders(request.messages) })
})] });
