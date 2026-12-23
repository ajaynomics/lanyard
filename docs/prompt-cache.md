# The prompt cache

A model reads the whole conversation on every call. The provider keeps what it
read for a few minutes, and a later call that begins with the same words reads
them back from that cache: faster, and at about a tenth of the price. On an API
key a miss costs money; on a subscription it uses up the usage limit faster.

## How long it lasts

An hour from when it was last read, for Anthropic's models, renewed by every
call that reads it. Anthropic's default is five minutes; the sidecar asks for
an hour (pi's `cacheRetention: "long"`, `cacheRetention` in `agent/runtime.mjs`)
because a person's replies are often more than five minutes apart, and a lapsed
cache reads the whole thread again. Writing to an hour's cache costs twice the
input price instead of 1.25 times; reading costs the same tenth. The Claude
subscription honours it. A summary (compaction) on Anthropic's models is asked
in the conversation's own request, as it was before the first message the
summary keeps, with one message after it. An earlier turn sent that very start,
so it reads the cache that turn wrote (`agent/patches.mjs`, until pi#12644 ships
upstream); on another provider's model it asks for no cache and gets none.

OpenAI keeps its cache for a few minutes. `Message::PromptCache#cache_ttl`
holds the figure for each reply, by the model that made it: `LONG` for
Anthropic's, `SHORT` for anyone else's.

## What starts it over

The cache holds a prompt from its start, so a change near the start makes the
provider read everything after it again. On a model that takes system messages
mid-conversation (`supportsMidConvoSystemMessages`, today's Claude models), a
change to the instructions instead appends a whole new copy of them to the
thread (`agent/current-instructions.mjs`): the earlier thread is still read
from the cache, but the copy is written to it and stays until a summary. A
change to the agent's name or address always starts over. Either comes from:

- the model, or its thinking level (`/model`, `/thinking`, the agent's settings);
- the agent's name, title, instructions, skills, channels or computer;
- its workspace's shared instructions, which follow its own, so a change to
  them starts over every agent of that workspace;
- its tools: switching one on or off, making a connector core or looked up, or
  a core connector's tools (a looked-up tool that `tool_search` loads is added
  after the rest, so it keeps the cache);
- a summary of earlier messages (`/compact`, or when the context fills).

Opus 5.5, Opus 5.6 and Sonnet 5.6 subscription turns, on the install's plan or
a person's own, send the selected effort in the request's top-level field. The
subscription endpoint can reject a trailing effort marker instead of a final
user message. The different encoding can miss the existing cache once; it
rewrites no stored history. Claude 5.6 is also asked to drop thinking that a
changed history no longer matches, which it would otherwise refuse. API-key
requests and summaries are unchanged.

## Tool changes keep the cache

A change to the agent's tools need not start the cache over: the sidecar adds
a new or changed tool after the ones the conversation already has, and the
rest of the thread is still read from the cache. Declared in another order,
every tool would be removed and declared again (pi-durable's `planTools`), and
Anthropic then drops the thread's earlier thinking and caches nothing, so the
next two requests read it all again. So:

- the sidecar keeps each conversation's tool order (`stableToolOrder` in
  `agent/runtime.mjs`, stored as pi-durable's `modelTools`), new and changed
  tools last;
- looked-up tools go to the sidecar as `lookup`, beside the tools, with code
  mode or without: the sidecar registers them deferred (`agent/extensions.mjs`),
  not in the model's tool list until its `tool_search` loads one, which is
  appended after the rest. A looked-up connector's refresh changes the
  definition's digest, so the sidecar installs it, but the prompt the cache
  holds does not change.

## What the thread shows

- **In Details, as the last reply's, when it missed:** "Cache missed: 84k tokens read again in full."
  and the likeliest reason: the cache had lapsed (and how long it had been),
  the model changed, or something the agent reads first changed. The count is
  what that reply read in full: its new words and those it wrote to the cache.
  After a summary the line says how far the prompt shrank: "Cache missed:
  earlier messages were summarized (252k → 61k); 38k new tokens read in full."
- **On the status line above the composer** (`conversations/_status_line`):
  nothing while the cache is warm. In its last five minutes (the last minute of
  a short cache), and once lapsed, it says what the next message will read
  again, counted down in the page. Hidden while the agent works, when the cache
  is in use.
- **In its Details:** how much of what the thread read came from the cache, and
  how long the cache stays warm.
- **In the composer's list:** `/model`, `/thinking` and `/compact` say they start
  the cache over.
- **On the agent's settings pages** that change what it reads first (General,
  Instructions, Skills, Tools, Channels, Computer): while the cache is warm, a
  note says a change starts it over and how much the next reply will read again.

## How a miss is told

When a reply is recorded (`Message#note_cache_miss`), it is compared with the
reply before it. If that one put at least 4,096 tokens in the cache and this one
read back less than half of them, it missed. The reason, in order:

1. a summary came between them;
2. the two replies ran on different models;
3. more time passed between their requests than the earlier reply's cache keeps;
4. otherwise, something the agent reads first changed.

Each reply is dated when its request began (`at` from the sidecar's `entryView`),
which is when its cache was read. A provider that caches nothing is never said
to miss.
