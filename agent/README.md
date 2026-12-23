# Pi Durable sidecar

A private Node process that runs the published `@earendil-works/pi-durable@1.6.1`
harness for the Rails application. Rails owns identity, authorisation, domain
state, every agent's definition and every business tool. The sidecar listens on
loopback only and holds no business rules.

## Agents and tools

Each submission from Rails carries the agent's definition: `{ instructions, model,
thinkingLevel, tools: [{ name, description, parameters }], capabilities, computer, digest }`
(`docs/design/CONTRACT.md`). The digest
is SHA-256 of the canonical JSON of everything else, and must match. The sidecar
installs each definition once as extension `bot.<digest>` (the name predates the rename and is kept), records which
definition each conversation runs (in its own store, so a restart reinstalls
them without asking Rails), and reconfigures a conversation from its next
request when the digest changes. A definition must name an offered model, and
its tools may not shadow the sidecar's own (`read`, `write`, `edit`, `bash`, `bash_task`,
`grep`, `find`, `visit_website`, `codemode`, `subagent`, `web_search`, `web_fetch`). Conversations never see
another agent's tools.

`capabilities` switches the sidecar's built-in abilities per agent: `codemode`
(one script calls several tools), `subagents` (a helper conversation) and
`web_search`, which also brings `web_fetch`. One table in `runtime.mjs` maps each to its
extension; an agent gets only those it names. There is no way to load extension code of an agent's own.

A helper (`subagent.mjs`) is a conversation the `subagent` call owns. Its
creating commit copies the scope and the definition mapping and records the
root conversation and call in its scope (`App.root`), so its tool calls reach
Rails as the root's (`callId` `<helper call>/<own call>`), its model requests
reserve the root's `maxRequests`, and it shares the root's computer folder.
The doorbell searches the owned tree, so a person can answer a helper's
question. The helper's running calls are copied into the call's details and
appear in the root's frames. While the helper's model is generating its line
also beats every `limits.helperBeatMs` (default 60000), so the root's frames go
on while it only thinks (never while it waits on a tool or a person): Rails ends a run that sends no frame or entry for 12
minutes (`Conversation::QUIET_LIMIT`).

Web search (`web-search.mjs`) ports `pi-web-search`'s requests: Anthropic
Messages with `web_search_20250305` on `claude-haiku-5-5`, as Claude Code when
the token is the subscription's (bearer, Claude Code's betas, user agent and
system block, and our billing block), and Codex Responses with `web_search` on
the ChatGPT subscription. The token comes from the same credential reader as
the chat's (`productionModels`), never the environment. A search reserves one
of the run's `maxRequests` and reports its usage.

Web fetch (`web-fetch.mjs`) reads one public page without a browser. It
checks every DNS answer and redirect hop against
private and reserved ranges, follows at most five redirects, stops after 30
seconds and reads at most 2 MB. It reads HTML, text, Markdown, JSON and XML,
and refuses images, PDFs and other binary files.

Every tool in a definition is a forwarder: it POSTs the call to Rails
(`/agent/invocations`, signed with the digest of the whole call) and returns
Rails' result. It is replay-safe because Rails' ledger answers a replayed call
from what it recorded. A tool declared with `files` (an argument of paths and
its limits) first reads those files from the agent's computer and posts each
to `/agent/uploads` (`attachments.mjs`); a replay reads them again. When Rails answers `waiting` (a person must approve or
answer), the call holds a durable wait until Rails rings its doorbell
(`POST /v1/conversations/:id/wakes {key}`, the key Rails named in its
`waiting` answer), the re-check interval passes
(`limits.recheckMs`, default 60 s, so a lost ring costs at most that), or the
deadline passes; then it asks Rails again. The wait carries no decision. A
re-ask that fails (Rails restarting, a request too slow to answer) is a missed
re-check, not the call's result: Rails keeps the answer until the deadline, so
the call waits on and the agent reads what Rails recorded. The call ends its
waits however it ends (an answer, an error, the deadline, or a replay after a
restart that finds its answer at once), found by its task and call, not by the
key (`endWaits`). A ring for a wait whose call has already ended settles it.
A call of the agent's own (not a script's or a helper's) also stops waiting
when a message is queued for the agent: it asks Rails once more with
`handBack: true`. Rails answers `handedBack` for an approval it takes back,
and the call ends with words saying so, so the step ends and the messages
are read; for any other card Rails answers `waiting`, and the call waits as
before without asking again (`docs/agent.md`, "Steers and cards").

## Messages and forks

A message is words or content blocks with up to four images (5 MB each, PNG,
JPEG, WebP or GIF); a model without image input is refused them
(`images_unsupported`). `POST /v1/conversations/:id/forks {requestId, at}`
copies a conversation up to entry `at` into a new one with the same scope and
definition, and an empty computer folder of its own. See
`docs/design/CONTRACT.md`.

`POST /v1/conversations {requestId, carry: {store, conversationId}}` makes a
thread that another install's sidecar ran, moved in with its workspace
(`docs/import.md`). `store` is a copy of that install's store in this
sidecar's storage folder, read from a private copy of it; the new thread
starts with what the model saw there, as one `app.carried` entry, which the
answer names (`carried`). Anything else is `invalid_carry`.

## Protected post-call summaries and reports

Both POST routes are private. Use the sidecar bearer (not the Rails callback
bearer) and send `actorId` and `workspaceId` as the recorded nonblank strings
for the conversation. Responses are JSON and not cacheable.

- `/v1/conversations/:id/phone-summaries` takes `requestId`
  (`voice-call-summary:<positive decimal Rails call ID, up to 19 digits>`),
  `transcript` (nonblank text, at most 32 KiB UTF-8), `model` (the exact
  offered `provider/modelId`), and `thinkingLevel` (one that model supports).
  Send `claudeRoute` only to name a configured Claude subscription route.
  If absent on a named-route install, only the first configured route is
  used. If the binding cannot be proved, no model is called.
- `200 {"summary":"…"}` confirms one finished summary, at most 2,000 UTF-8
  bytes. `200 {}` means no confirmed result: for example a duplicate, a pause
  or revoked permission, a refused or unavailable model/route, or a timeout.
  An admitted request spends its one attempt in SQLite before dispatch.
  Only its request-key marker is stored, not the transcript or the answer.
  A lost response or a crash after that commit cannot be replayed. Rails
  must not treat `{}` as an empty summary to publish.
- The model sees only the fixed summary prompt and the transcript, not the
  conversation, its tools, files, or agent definition. The sidecar checks
  Rails permission before dispatch and again before releasing the answer.
  No SDK retries, app or provider fallback, cache requests, or continuation.
  With provider SDK debug logging enabled, no summary is attempted.
  The attempt deadline is 20 seconds; the provider stream is cut at 512 KiB.
  Some subscription APIs do not accept a requested token cap. These limits
  do not change a provider's own retention policy. Allow more than 20 seconds
  in the Rails client if it needs to receive the sidecar's deadline response.
- `/v1/conversations/:id/phone-reports` takes `requestId` (nonblank string,
  at most 1,024 characters) and `content` (nonblank text, at most 4,096 UTF-8
  bytes). Rails must send only a final notice or result, never raw transcript
  text. The first request appends one durable `app.message` entry with role
  `user` and the request ID. A repeat with identical content appends nothing.
  Both return `200 {}`. Rails pulls the entry; no agent turn, tools, phone
  marker, or run notifications are started.
- `/v1/conversations/:id/sent-texts` is the same for a text the app already
  sent for the agent (`Conversation#record_sent_text`): `requestId` starts
  `sent-text:`, and `author` is `{ sender }`, the agent's name, kept on the
  entry. A repeat with other content or another sender is `409
  request_conflict`. It sends nothing; a sent code's digits never reach it.

Other responses are `400 invalid_json` for a malformed or non-object body,
`401 unauthorized` for a missing/wrong bearer, `404 not_found` for an absent
conversation or mismatched scope, `409 request_conflict` for a report key
reused with different content, and `413 request_too_large` for JSON over
256 KiB (summary) or 32 KiB (report). Both routes can return `422` with
`invalid_actor`, `invalid_workspace`, `invalid_fields`, or `invalid_request`.
The report may also return `invalid_content`. The summary may return
`invalid_transcript`, `invalid_model`, `model_unavailable`,
`invalid_thinking_level`, or `invalid_claude_route`. The usual `503 not_ready`
and `500 operation_failed` (unexpected server failure) also
apply. Error bodies are `{"error":"code"}`.

## Models

Which models an agent may choose is Rails' allow-list (`config/pi_durable.yml`).
The sidecar runs every model in pi-ai's catalogue for each provider it holds a
credential for: a key (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`), or a
subscription signed in from Rails' owner console through
`/v1/subscriptions/:provider` (`SUBSCRIPTION_VAULT_KEY` seals both):

- Claude: `CLAUDE_SUBSCRIPTION_FILE` (`claude-subscription.mjs`), never with
  `ANTHROPIC_API_KEY`.
- The install's AI gateway: `GATEWAY_URL` and `GATEWAY_KEY`, both or neither
  (`ai-gateway.mjs`, provider `gateway`). Claude's models from pi's catalogue,
  at the catalogue's prices, under routes such as `gateway/bedrock/claude-opus-5-5`;
  one key for the install, in the gateway's `apikey` header (or `GATEWAY_HEADER`'s). Only client
  workspaces' agents use them, and only them: Rails says which
  (`GATEWAY__WORKSPACE_IDS`, `AiGateway`) and is asked at every model request,
  which says whether it goes to the gateway (`gateway`); a refusal stops the
  run as `gateway_only` or `gateway_not_allowed`. Web search isn't offered on
  these models yet.
- ChatGPT: `CHATGPT_SUBSCRIPTION_FILE` (`chatgpt-subscription.mjs`, provider
  `openai-codex`, beside `openai`). The owner pastes back the
  `localhost:1455` address its sign-in ends on (`openai-codex-oauth.mjs`).

`GET /v1/models` lists them with pi-ai's facts (name, thinking levels, images,
context window) for Rails' agent settings. A definition may name any thinking
level; the conversation runs at the nearest one its model supports.
`AGENT_MODEL_MODE=local` adds `local/stand-in` (`local-model.mjs`): a
scripted stand-in that streams replies and maps a few plain commands to tools,
costs nothing and calls no one. With no provider the sidecar is not ready
(`provider_credential_missing`). An agent's model is used or the run fails; none
is a fallback.

## Pushes to Rails

While a conversation runs, the sidecar POSTs `/agent/frames` (`{ conversationId,
seq, busy, tail, thinking, tools, failure }`, the whole live reply text and the
last 4 KB each running tool has printed, about every 100 ms; `seq` only grows,
across runs and restarts; the last frame adds the conversation's `usage`) and
`/agent/syncs` (`{ conversationId }`) when entries commit; Rails then pulls
`GET /v1/conversations/:id/entries?after=<entryId>`. Both are best effort.

## Execution modes

| `AGENT_EXECUTION_MODE` | Tools | Use |
| --- | --- | --- |
| unset or `none` (default) | No local computer | Production |
| `trusted-local-single-tenant` | Offers a local computer: an agent whose definition asks for one gets the native coding tools in `<cwd>/conversations/<id>` | One trusted tenant on a local machine; the test fixtures |

An agent gets `read`, `write`, `edit`, `bash`, `grep` and `find` (and `bash_task` where it says `backgroundBash`) only when its definition names a
computer the sidecar offers (`computers.mjs`). `SPRITES_TOKEN` with
`SPRITES_IMAGE` offers Sprites, reached through `sprites-bridge.mjs` and, inside
the Sprite, `sprite-relay.mjs` and the pi-env daemon; see `docs/agent.md`.

Any other value fails readiness with `invalid_execution_mode`.

`AGENT_SHELL_NETWORK=isolated` (the `shellNetwork` option) runs every
tool shell command in a fresh unprivileged user and network namespace
(`unshare --user --map-current-user --net`). The shell then has no route off the
host, not even to host loopback. Readiness fails with
`shell_isolation_unavailable` when the kernel or container refuses user
namespaces. This covers tool shells only.

The `shellTmpDir` option sets the tool shell's `TMPDIR` and where truncated
tool output is spilled. Unset, both use the host temporary directory. The sidecar's own Node process keeps
the host network, which it needs for Rails and the model provider.

One sidecar serves every workspace. A working directory is not a sandbox:
in trusted mode, a shell can read other workspaces, the Durable store, its
ownership lock and the sidecar configuration. Use trusted mode only where every
user is the same trusted operator. No per-workspace isolated execution
environment ships with this template. The tool shell gets a minimal environment
(`PATH`, `LANG`, `HOME`, `TMPDIR`) and does not inherit sidecar, provider or Rails
secrets.

## Listening

The sidecar listens on `127.0.0.1:$PORT` (default 4397). Set `AGENT_SOCKET`
(the `socketPath` option) to an absolute path to listen on a Unix
socket with mode 0600 instead, for a Rails container that shares the volume.
A leftover socket file is replaced only by a sidecar that is ready, and so
already owns the store; any other file at that path refuses to start.

## Readiness

`GET /up` returns `{ ready, reason }`. The reason is a fixed category. It never
includes a path, token, stack or raw error:

| Reason | Action |
| --- | --- |
| `store_already_owned` | Another sidecar holds the store. Stop it first. |
| `storage_unavailable` | The store cannot be created or locked, for example a read-only directory. |
| `store_recovery_failed` | A retained store exists but cannot be opened or recovered. Restore a snapshot. |
| `incompatible_definitions` | Retained work needs a task definition this build lacks. Deploy a compatible build. |
| `approved_model_unavailable` | A provider's key does not answer for its own models. No other model is used. |
| `provider_credential_missing` | No provider has a key or subscription, and `AGENT_MODEL_MODE` is not `local`. |
| `shell_isolation_unavailable`, `invalid_execution_mode` | Fix that setting. |
| `anthropic_credential_ambiguous`, `claude_subscription_invalid`, `chatgpt_subscription_invalid` | Give Claude one credential: a key or a subscription. A subscription needs an absolute file, a 64-hex vault key and an environment. |
| `claude_lending_invalid`, `chatgpt_lending_invalid`, `chatgpt_credential_ambiguous` | Lend only a grant of your own; borrow with an absolute socket path and a secret of 32 characters or more. Borrow ChatGPT or sign in to it here, not both. |

Work that crashes the process repeatedly is ended after `limits.restartLimit`
(default 5) crashes in a row. Durable gives the cut-off tool call an error result (or
ends the run); the sidecar then refuses the run's next model request at the
Models seam, so the run stops without an answer. The conversation reports
`blocked` with failure reason `restart_limit`. It is not retried silently.

## Run policy

- **Turns, as in pi.** A turn has no time limit and no cap on its tool
  rounds: it runs until the model answers or the person stops it. A model
  request that sends nothing for `limits.requestIdleMs` (default 300000, pi's
  provider idle timeout) is given up, `request_timeout`;
  a web search gets the same time. `limits.maxRequests` (default 300) is a safety stop for an agent
  stuck in a loop, `request_limit`; it counts from the newest message the
  conversation received, so a steer or a follow-up starts it again. Messages
  queued behind a run that fails stay queued, as pi keeps them, and go in with
  the next message.
- **Retries.** A retryable provider error (rate limit, overload, 5xx, timeout)
  is retried by Durable up to `limits.maxRetries` times (default 2; 0 disables),
  with exponential backoff from `limits.retryBaseDelayMs` (default 2000 ms,
  capped at 30 s). Each attempt passes the Models seam and reserves a request
  in `limits.maxRequests`. A model request a crash cut off counts as a failed
  attempt; with no retry left the run ends with reason `interrupted`. SDK
  retries inside one attempt stay off.
- **Compaction.** Durable's automatic compaction is on: block to summarise
  at `min(180000, contextWindow - 16384)` tokens, start in the background
  32768 tokens earlier, keep about 20000 recent tokens verbatim. The 180,000
  (`COMPACT_AT_TOKENS`, chosen for cost: `docs/agent.md`, "Summaries";
  every `anthropic/` or `anthropic-api/`
  Claude model with a larger window but Haiku on the key defaults to
  `458752` = `448 * 1024` via `compactAtTokens`; a definition's `ownClaude` keeps Claude at 180,000, and
  `anthropic/claude-opus-5-6` at 300,000; the `compactAtTokens` option
  overrides all routes) becomes a per-model
  `reserveTokens` override for every route with a larger window, computed at
  boot; `GET /v1/models` reports each model's `compactAt`. The `compaction` option
  overrides
  `enabled`, `reserveTokens`, `keepRecentTokens` or `backgroundTokens`.
  `POST /v1/conversations/:id/compactions` asks for one now. Summaries are
  model requests and count toward `maxRequests`. The snapshot still shows
  every entry, with each summary in place as role `summary`.
- **A refused summary.** A summary the model's provider refuses for safety
  (its raw stop reason: Anthropic's `refusal` or `sensitive`, OpenAI's
  `content_filter`, Google's `SAFETY` and kin, a Bedrock guardrail; never its
  words) is asked once more of a fallback model: the `summaryFallback` option
  (an offered route, or `false` for none), else the cheapest other
  offered route of the same provider whose window holds as much (another
  provider's only when none does). The summary then ends with a line naming
  the model that wrote it, and usage counts both requests under their models.
  Refused there too, the summary fails as `refused`, and for
  `limits.summaryBackoffMs` (default 30 minutes) no summary starts on its own
  (Durable's threshold compaction is declined, so each turn goes on with the
  context it has); `/compact`, and a summary an overflowing window forces,
  still run. A summary that succeeds ends the back-off.
- **Shell commands.** A `bash` call stops after `limits.bashTimeoutMs`
  (default 600000, 10 minutes; `BASH_DEFAULT_TIMEOUT_SECONDS` in
  `bash-limit.mjs`). A `timeout` the model gives is cut to 10 minutes
  (`BASH_TIMEOUT_CAP_SECONDS`, the default) rather than refused: longer work
  runs in the background and is polled, under the run's 12-minute quiet limit
  (`Conversation::QUIET_LIMIT`). An install's `bashTimeoutMs` above the cap
  stops the sidecar at boot. At the limit
  the computer kills the command's whole process group (locally, and on a
  Sprite or over SSH through the pi-env daemon), so a pipeline and what it
  put in the background end too; the agent gets an error naming the limit,
  after the output so far. The tool's description says both numbers.
- **Background commands.** `bash` with `background: true` returns at once
  with a task id; `bash_task` lists the conversation's, shows one's state and
  output tail, or kills it (`bash-tasks.mjs`). A task is its conversation's
  alone: another conversation's id reads as no such task. It runs through the
  same computer environment, stops after an hour (`BASH_TASK_SECONDS`), at the
  person's Stop and when Rails ends a stalled run (both `cancel`), and when the
  sidecar closes, each ending its whole process group. At most 4 run per
  conversation and 8 per workspace, each keeping the last 32 K characters of
  output (from a whole line; a longer single line is cut). Ended ones are kept
  8 per conversation and 32 per workspace, the oldest going first. No bound is
  the sidecar's, so one workspace never holds back or pushes out another's.
  Only a definition with `backgroundBash: true` gets them, which Rails sends
  outside self-serve workspaces (`Agent#background_bash?`); elsewhere `bash`
  says nothing of them and refuses `background: true`. Helpers have
  neither. The sidecar keeps them in memory: a crash forgets them.
- **Progress persistence.** Streamed answers and tool output are stored within
  `limits.persistWithinMs` (default 100 ms; Durable's own default is 1000 ms),
  so a crash loses at most about that much streamed text.

## Not here

The sidecar runs no MCP client, no file-based skills and no
extension modules: an agent's instructions and tools live in Rails and arrive in
its definition. The one file it reads is the agent's notes file (`AGENTS.md` on
its computer, when the definition's computer says `notesFile`), appended to
the instructions when a run starts. Code mode is the one sandbox: Pi Durable's `codemode` tool
(QuickJS in a worker thread, at most 64 MB per script), offered to every
conversation; a script reaches only the conversation's own tools.

## Store ownership

`<store>.owner.sqlite` is held with `BEGIN EXCLUSIVE` before the Durable store
opens for writing. The kernel releases it when the owner exits, including on
`SIGKILL`. There is no lease, PID check or lock deletion. A second process gets
`store_already_owned` and reports not ready.

The lock relies on advisory locks on a local filesystem. A store on a network or
shared volume mounted by more than one host is unsupported. When replacing a
deployment, stop the old sidecar before starting the new one.

## Snapshot and restore

```sh
node store.mjs snapshot <store.sqlite> <snapshot.sqlite>
node store.mjs restore  <snapshot.sqlite> <fresh-store.sqlite>
```

- Both take the same ownership lock, so they refuse while a sidecar runs.
- Neither loads a model provider, harness or extension.
- A snapshot is a consistent `VACUUM INTO` copy that includes committed WAL
  data. It passes `PRAGMA integrity_check` and is published by rename. A
  `<snapshot>.manifest.json` with its SHA-256 is written last. A snapshot without
  a manifest is incomplete.
- Restore writes only to a fresh path. It checks the digest and SQLite
  integrity before the store appears.
- The command prints a JSON category. It exits 0 on success, 1 on refusal and
  64 on a usage error.

## Evidence notes

- **A13/A22, request bound:** each provider request, including one re-issued
  after recovery, reserves a slot in the persisted request bound. The slot is
  reserved immediately before dispatch, at the `Models` seam. A recovered
  conversation can therefore use fewer fresh requests than `maxRequests`. This
  is deliberate: the bound caps requests actually sent, not distinct turns.
  Hook exceptions are not used as hard limits.
- **A15/A21, cancellation:** the person's Stop records and joins the live tasks
  in the conversation and their owned work, excluding background helpers.
  It does not call `Conversation.abort()`, which also withdraws queued inputs.
  The stalled-run recovery path still uses that broader operation. A retry
  re-settles only the recorded work. Reopening the store re-aborts any
  recorded task that is still live.
- **Snapshot DTO:** `GET /v1/conversations/:id` returns only
  `{ id, entries, pendingInputs, status, failure, usage }`. `entries` is the
  whole history, paged from the store (Rails reads the page through
  `GET .../entries` instead and uses this only for `status` and `usage` on a page load).
  `failure` is `null` or `{ reason }`, why the newest
  run ended without an answer (`model_error`, `interrupted`, `restart_limit`,
  `aborted`, `turn_limit`, ...); its detail text never leaves. Task identities, scope
  bindings and raw Durable state are not exposed. `pendingInputs` lists the
  calls waiting for a person (`{ id, kind: 'person', expiresAt }`); the question
  or approval itself is Rails' record. `status` is one of `idle`, `running`,
  `waiting`, `done`, `error`, `cancelled` and `blocked`.
- **Usage:** `usage` sums the runtime's `pi.usage` rows once each: `input`,
  `output`, `cacheRead`, `cacheWrite`, `totalTokens`. `cost` is
  `{ estimatedTotal: null, basis: 'price_unavailable' }` unless the model route
  has catalogue prices. Even then it is an estimate, not a provider bill. The
  last frame of a run carries the same totals. Each assistant entry in
  `GET .../entries` carries its own reply's `usage`, with `cost` a plain number
  (0 when unpriced).
- **Images:** in trusted mode, reading a file named as an image (`.png`,
  `.jpg`, `.bmp` and similar) that is not a decodable image fails with an error.
  It is never handed to the model as text.
