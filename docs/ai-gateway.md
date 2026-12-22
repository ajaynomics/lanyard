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
`{GATEWAY_URL}/v1/messages` (a trailing `/v1` in the setting is dropped), with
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

- **Address.** https to a host with a dotted name; never this machine, an IP
  address, a single-label name, a username or a query. A trailing `/v1` is
  dropped. A name that resolves to a private address is not refused yet.
- **Failures.** As the install's: a redirect or a web page fails the turn,
  nothing is followed, and nothing falls back to the install's.
- **Web search** refuses it: the key goes only to its gateway.
- It is not a client workspace's gateway: `gateway/` models stay the
  install's, and the line above is unchanged.
