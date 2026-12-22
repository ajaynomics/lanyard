import { CHANNEL, utcClock } from './batches.mjs';

// The out-of-band inbox (#85): a message from someone else that waits for the
// agent's turn to end is announced at the agent's next step, between tool
// calls, so a long turn does not go on blind to it (#96): how many wait and,
// for the first ten, each one's id, who sent it and how it starts, so the
// agent can take them in sooner by id (Rails' waiting_messages tool) without
// listing them first. Their words are untrusted, so only their first line,
// cut short and quoted, is repeated.
const START = 80;

const textOf = content => typeof content === 'string' ? content : content.filter(block => block.type === 'text').map(block => block.text).join('');

function start(text) {
  // Rails' note about a received message ends at its first blank line (Conversation.received).
  const body = CHANNEL.test(text) && text.includes('\n\n') ? text.slice(text.indexOf('\n\n') + 2) : text;
  const line = body.split('\n').map(each => each.trim()).find(Boolean) ?? '';
  return line.length > START ? `${line.slice(0, START - 1)}…` : line;
}

const LISTED = 10;

function listed({ id, content, author }) {
  const text = textOf(content);
  const channel = text.match(CHANNEL)?.[1] ?? 'A message';
  const from = author?.sender ? ` from ${author.sender}` : '';
  const opening = start(text);
  return `- ${id}: ${channel}${from}${opening ? `, starting "${opening}"` : ''}`;
}

// `items`: the messages from others that wait, oldest first, each { id, content, author }.
// `at`: when the note is written, which it says; it is stored, so it never changes.
export function waitingNote(items, at) {
  const one = items.length === 1;
  const more = items.length - LISTED;
  return `[Waiting in your inbox: ${items.length} ${one ? 'message' : 'messages'} from others. Now ${utcClock(at)}. ` +
    `${one ? 'It comes' : 'They come'} in when you finish; take ${one ? 'it' : 'them'} sooner, with waiting_messages, ` +
    `only if ${one ? 'it' : 'one'} could change what you are doing now.` +
    items.slice(0, LISTED).map(item => `\n${listed(item)}`).join('') + (more > 0 ? `\n- and ${more} more` : '') + ']';
}
