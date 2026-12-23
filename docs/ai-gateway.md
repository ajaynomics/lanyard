# The AI gateway

An install may send some workspaces' model traffic through an AI gateway of
its own, in place of its other providers. Those are **client workspaces**.
Their traffic must never reach the install's other providers (the Claude
subscription or routes, ChatGPT, an API key), which keeps a client's data
where it was agreed and its bill on the gateway.

## Settings

| Setting | Read by | What |
|---|---|---|
| `GATEWAY_URL` | the sidecar | The gateway's address: https, or plain http only to this machine or a single-label name (a container beside it). |
| `GATEWAY_KEY` | the sidecar | The install's one key for it, sent in its `apikey` header. Never in Rails. |
| `GATEWAY_HEADER` | the sidecar | The header the key goes in, if not `apikey`, for the install's gateway and a workspace's own. Never `x-api-key` or `Authorization`. |
| `GATEWAY__WORKSPACE_IDS` | Rails | Client workspaces' ids, comma-separated. Blank: none. |

`GATEWAY_URL` and `GATEWAY_KEY` go together: one without the other stops the
sidecar at boot (`gateway_settings_incomplete`). Each request goes to exactly
`{GATEWAY_URL}/v1/messages` (an optional safe path prefix is kept, and a
trailing `/v1` or `/v1/messages` in the setting is dropped; dot segments
`.`/`..`, empty segments `//`, backslashes, non-unreserved characters, and
paths over 256 characters are refused), with
the key in its header only, and the model as its route without `gateway/`
(`bedrock/claude-sonnet-5-5`). Redirects are not followed: a redirect or a web
page fails the turn with "The AI gateway asked for a browser sign-in." A list that isn't workspace
ids stops Rails at boot.

## The line

- **Models.** The gateway's models are Claude's, from pi's catalogue, under
  provider `gateway` (`gateway/bedrock/claude-opus-5-5`, Sonnet and Haiku), on
  `config/pi_durable.yml`'s list. A client workspace's agents see and may
  choose only those; any other workspace's agents see and may choose none.
  That holds in settings, `/model`, the command menu, helpers, workflow steps
  and the model's validation (`Agent.models_for`, `ModelCatalog`).
- **Every request.** The sidecar asks Rails before each model request and web
  search, and says whether it goes to the gateway; one that can't say isn't
  sent. Every other check says it is a tool's (`tool`), so a check that says
  neither is refused in a client workspace. Rails refuses a request on the wrong side
  (`AiGateway.refusal`): the run stops before anything is sent, and the
  thread says why, `gateway_only` or `gateway_not_allowed`. This also holds
  for an agent already on another model, a summary's fallback model, and an
  agent whose workspace is taken off the list.
- **New agents.** A new agent starts on its workspace's side: in a client
  workspace, the gateway's version of the model it would have had (Sonnet
  for Sonnet), or the gateway's Opus.
- **Sign-in.** Someone invited into a client workspace is given no starter
  agent of their own at their first sign-in, and lands in that workspace.
- **Voice.** A client workspace's agent takes and places no phone calls: the
  voice model is another provider.
- **Spend.** Usage, the usage page and the monthly ceiling count the gateway's
  spend like any other, at the catalogue's prices.

Web search isn't offered on the gateway's models yet; it fails closed.

## A workspace's own gateway

A workspace's owner may connect a gateway of their own on the workspace's
Models page, in place of a Claude plan or key: its address and its key,
pasted once and sealed together (`Credential`, kind `gateway`). It runs
Claude's models: the agent keeps its `anthropic/` model, and each of its model
requests goes to `{address}/v1/messages` with that key in `GATEWAY_HEADER`'s
header and the gateway's route for the model (`bedrock/claude-opus-5-5`),
never to the install's providers or gateway. The sidecar is handed the
address and key at each request (`modelCredential`) and holds neither.

- **New agents.** One starts on the install's default only where a credential of
  its workspace's or its owner's runs that model. Else it is saved with one of
  the gateway's own (`own-gateway/…`): the default if the gateway lists it, else
  the fixed 5.5 route of its family (`AiGateway.starting_model`), so it never
  thinks on the install's plan.
- **Address.** https to a host with a dotted name; never this machine, an IP
  address, a single-label name, a username, a query or a fragment. An optional
  path prefix is allowed (`[A-Za-z0-9._~-]+` segments, up to 256 characters);
  dot segments (`.`/`..`), empty segments (`//`), backslashes, and
  percent-encoded or other non-unreserved characters are refused. A trailing
  `/v1` or `/v1/messages` is dropped before appending `/v1/models` or
  `/v1/messages`. DNS resolution is checked and pinned to a public IP before
  connecting in both Rails and the sidecar.
- **Save check, model switch, and confinement.** Saving sends one short real
  message (`max_tokens: 1`, top-level `output_config: { effort: "low" }`, one
  small tool, `messages: [{ role: "user", content: "hi" }]`) to
  `{address}/v1/messages` with the key in `GATEWAY_HEADER` (default `apikey`),
  trying the current assistant's model first, then Opus 5.6, Opus 5.5, Sonnet 5.5,
  and Haiku 5.5 (from `/v1/models` when available, otherwise Bedrock and bare
  Claude names). HTTP 401 or 403 at any point refuses the save with `"Your
  gateway refused this key. Acorn sends it in the header named <header>. Check
  that your gateway accepts it there."` (reading `AiGateway.header`, never
  hardcoded). HTTP 400 or any 2xx body that is not a real Claude message
  (`type: "message"`, `content` array, `model` string) never counts as proof of
  a good key. HTTP 404 JSON or non-HTML 503 advances to the next candidate; if
  none answers, nothing is saved or switched (`GATEWAY_NO_MODEL`). On the first
  valid Claude reply, saving switches the office's assistants (and new
  assistants) to `own-gateway/<id>`, turns on `workspace.gateway_only` (recording
  that saving the gateway switched it on), and names the working model in the
  flash. Removing the gateway lifts `gateway_only` and restores prior models only
  if saving the gateway turned it on; admin-set confinement stays on. Assigning
  an assistant is refused while the office is confined to its own gateway, and
  `own-gateway/*` models never fall back to the basic plan. Refreshing models
  keeps `verified_model` when `/v1/models` fails. Customer gateway requests send
  effort at top level and disable mid-conversation effort markers and
  `tool_addition` blocks (`supportsMidConvoEffort: false`,
  `supportsMidConvoToolChanges: false`).
- **Failures and boundaries.** In an own-gateway `gateway_only` office, all
  replies, helpers, and summaries stay on `own-gateway/*` with zero silent
  fallback to the install's key (`summaryFallback` is off); a later gateway
  failure stops the turn cleanly (`own_credential_rejected` on 401/403, or a
  clear turn error on 5xx/redirect/HTML) so the message can be sent again.
  Web search and new live phone calls are turned off with plain-language wording
  (live calls need the call box and the install's voice setting; a call already
  in progress when a gateway is saved finishes on OpenAI), and
  `TelnyxVoicemailJob` skips OpenAI transcription while keeping the local
  recording and delivering caller/time/length metadata immediately. `web_fetch`
  continues to fetch public web pages directly over HTTP without calling any
  install AI provider. Pre-existing offices with `gateway_only: false` and
  single-assistant gateways keep their chat behavior unchanged until re-saved,
  while live OpenAI phone calls and OpenAI voicemail transcription are off for
  any office, owner, personal office (for a taken-over assistant), or assistant
  with a gateway saved (`AiGateway.blocks_openai_voice?`, whether saved before
  or after this release, or on a single assistant).
- **Web search** refuses it: the key goes only to its gateway.
- It is not a client workspace's gateway: `gateway/` models stay the
  install's, and the line above is unchanged.
