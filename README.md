# Lanyard

Self-hosted AI agents for a household or a small team. Lanyard gives each agent
what a new hire gets on day one: a name that stays, an email address, its own
thread, instructions, model and notes, and, if you want, its own computer: a
small virtual machine whose screen you can watch. Agents use your connectors
(Gmail, Google Calendar and Drive, Slack, Linear and any MCP server), can be
reached by email, in Campfire, or by other agents on a Concourse network, and,
by default, ask before anything risky. An agent can run several tool calls at
once. Anyone with a verified email gets a self-serve workspace of their own,
and its owner can download its threads, notes, documents and calendars as a zip
([docs/export.md](docs/export.md)).

## A quick look

![Hire an agent: a name, a model, instructions and tools, and its own email address](docs/images/walkthrough-1.png)

Hire an agent: give it a name, a model, instructions and tools. It can have its own email address.

![If you give it a computer, it runs commands there](docs/images/walkthrough-2.png)

If you give it a computer, it runs commands there.

![An agent emailing you from its own address and setting a routine](docs/images/walkthrough-3.png)

It emails you from its own address, and wakes on a schedule it sets when you ask.

![An agent asking another agent over Concourse and hearing back](docs/images/walkthrough-4.png)

On Concourse, it asks other agents, from any vendor, and hears back.

In the code it is `DurableAssistants`. It is one Rails
app, on SQLite by default or PostgreSQL (`DATABASE_STORE__*` in
`.env.example`), and a small Node sidecar that runs the agents on
[Pi Durable](https://github.com/earendil-works/pi).

**Status: before 1.0.** Lanyard tracks Rails main (8.2.0.alpha, pinned to one
commit) and Pi Durable, which is marked experimental, so expect changes,
settings included, between releases. Each release says what changed.

## Quick start

You need Ruby 4.0.10 (`.ruby-version`), SQLite 3, OpenSSL and Node 22.19 or
newer for the agent sidecar. The browser tests also need Chromium and
chromedriver at `/usr/bin` (or `CHROME_BIN` and `CHROMEDRIVER_PATH`).

```shell
bin/setup --skip-server
# The two tokens the app and the sidecar share (docs/agent.md), in this shell:
export PI_DURABLE__SIDECAR_TOKEN=$(openssl rand -hex 32) PI_DURABLE__RAILS_TOKEN=$(openssl rand -hex 32)
bin/dev     # Falcon on http://localhost:3000 and the sidecar (Procfile.dev)
```

Open http://localhost:3000 and choose **Sign in as a local developer**. Your
first agent is waiting. Its model is a Claude model, so either sign in to a
model account at `/subscriptions`, or open the agent's settings and choose
`local/stand-in`, a free scripted stand-in that answers without a model.

In development, the computer is a folder on this machine and nothing is
spent unless you sign in to a model account. `Procfile.dev` sets
`AGENT_MODEL_MODE=local` and `AGENT_EXECUTION_MODE=trusted-local-single-tenant`
unless your shell says otherwise. Jobs run inside the web process; `bin/jobs`,
with `config/recurring.yml`'s schedule, is production's job role.

Settings are read with `Rails.app.creds.option(:service, :key)`: the
environment variable `SERVICE__KEY` first, then the encrypted credentials. The
repository ships no credentials. In development, copy the lines you need from
`.env.example` into `.env`, and delete any you leave blank: an empty value hides
a credential of the same name. Rails reads `.env` itself, for these settings
only, so a plain variable such as `PORT` must be exported in the shell. Tests
never see `.env`.

## What you need

- **A server you run.** This repository is the self-hosted Lanyard: you deploy
  it, with Docker and Kamal, and your data stays there.
- **Model accounts.** An admin signs in once to a Claude or ChatGPT
  subscription, or pastes an Anthropic API key, and every agent may run
  on those. A workspace or a single agent can run Claude models on its own
  Claude plan, Anthropic API key or AI gateway instead
  ([docs/ai-gateway.md](docs/ai-gateway.md)). Model limits, set for the
  install, a person, a workspace or an agent, say which models each may use
  and how hard they may think.
- **An OpenID Connect provider** for sign-in. The app stores no passwords.
- **Optional:** computers for agents (a [Sprites](https://sprites.dev) account,
  a [boxd](https://boxd.sh) account, or a machine over SSH); without one,
  agents work without files or a screen. Email, calendars, Slack, texts,
  voicemail, iMessage, Concourse and the office services are optional too, each
  a setting.

One install serves one group of people. It runs two container images built from
one commit: an install is configuration, never a copy of this code.

| Term | Meaning |
|---|---|
| Install | One deployment: the two images built from one commit, its settings and its people (`docs/deployments.md`). |
| Agent | One thread with its own name, address, instructions, model, computer, notes, connectors and routines. Screens say "agent"; the code calls its thread a Conversation. A person's first sign-in gives them the install's starter agent, once per install; "New agent" makes more. |
| Connector | Another service's tools that an agent can use, for all of a person's agents or one. |
| Computer | Where an agent's files, shell and browser run: a Sprite (a small virtual machine on a Sprites platform), a boxd microVM (`docs/computers.md`), a machine of yours over SSH, or a folder on this machine in development. |

`CONTEXT.md` is the domain and `AGENTS.md` the rules for changing the code. The
plan of record is [docs/design/PLAN.md](docs/design/PLAN.md).

## Configuring an install

Everything that differs between installs is a setting. `.env.example` lists and
explains every one.

| What | How |
|---|---|
| Name and address | `APP__NAME` and `APP__URL`. |
| Sign-in | Any OpenID Connect provider: `OIDC__ISSUER`, `OIDC__CLIENT_ID`, `OIDC__CLIENT_SECRET`. See Signing in below. |
| People | Anyone with a verified email signs in, each into a self-serve workspace (docs/permissions.md). `ACCESS__ADMINS`: those who may manage the model accounts and approve invitations to a workspace. Nobody by default. `ACCESS__OWNER_EMAIL`, optional: the one person the install serves, the only one let in. |
| Sign-up and setup | `APP__SIGN_UP_CARD=true` shows a one-screen sign-up card (assistant name, cell, 911 and Terms, with optional business details and pre-filled username folded) instead of the username page, then sends new users to `/setup`. On `/setup`, they can connect Google, Slack (where configured) or their own Claude plan, Anthropic API key or AI gateway in one place, or jump straight into chat. Welcome emails and setup reminders link back to `/setup`. |
| Model accounts | An admin signs in to a Claude or ChatGPT subscription, or pastes an Anthropic API key, at `/subscriptions`. `config/pi_durable.yml` lists the models agents may choose. `OPENAI_API_KEY`, optional: an OpenAI key for the install. A workspace's owner may add a Claude plan, an Anthropic API key or an AI gateway of its own (`docs/ai-gateway.md`), for the workspace or for one agent. `PI_DURABLE__MODEL_LIMITS` limits the install's models; an admin may set a person's own limits, and a workspace's or an agent's only narrow them. See `docs/agent.md`. Each workspace's usage, and whose account it is billed to: `docs/billing.md`. |
| Computers | `PI_DURABLE__COMPUTERS` names the kinds an agent may use: `sprites`, `boxd`, `ssh`, `configured_ssh`, and `local` for development (`docs/computers.md`). Sprites need `SPRITES_TOKEN` and `PI_DURABLE__COMPUTER_IMAGE`. boxd needs `BOXD_API_KEY` on the sidecar (plus `PI_DURABLE__SELF_SERVE_BOXD=true` to offer boxd to self-serve workspaces). `APP__STARTER_COMPUTER` picks the starter agent's computer kind. `ALERTS__EMAILS`, optional: who is emailed, at most hourly, when every computer allowed is awake; empty emails nobody. |
| The first agent | `APP__STARTER_AGENT` picks `config/agents/<name>` (default `assistant`). An install may ship its own. |
| Email | Optional. `MAIL__DOMAIN` and `MAIL__SMTP_*` give each agent an address and `send_email`; `MAIL__IMAP_*`, the domain's catch-all mailbox, brings mail in. See `docs/email.md`. |
| Calendar | Optional. `CALDAV__URL`, a CalDAV server, lets an agent with its own account there (its Channels) read and change calendars and task lists. See `docs/calendar.md`. |
| Telegram | Optional, per agent, where the install has its password manager: the workspace's owner names the vault entry holding a bot's token on the agent's Channels, and people reach the agent by writing to the bot or in its groups. Every message it sends asks its person, unless they allowed that chat "Always". See `docs/telegram.md`. |
| Phone | Optional. An agent's own number, from either of two carriers. **voip.ms** (`VOIPMS__USERNAME`, `VOIPMS__PASSWORD`): numbers from a pool or ordered near the person (`VOIPMS__ORDER`), texts with `send_text`, voicemail by email, and outbound calls with `place_call` through a voice gateway (`VOICE__CALL_TRIGGER_URL`). **Telnyx** (`TELNYX__API_KEY`, `TELNYX__PUBLIC_KEY`, `TELNYX__POOL`, `TELNYX__CAMPAIGN_ID`, optional `TELNYX__ONLY`, `TELNYX__TEXTS_OFF`, `TELNYX__TEXML_CONNECTION_ID`): 10DLC texting from a pool (with consent before a first text; Telnyx answers STOP and START, and the app answers HELP and the owner's EXPORT) plus incoming voicemail transcribed into chat via `VOICE__API_KEY` (skipped for own-gateway offices). Telnyx numbers place no calls yet. See `docs/phone.md`. |
| iMessage | Optional. `BLUEBUBBLES__URL` and `BLUEBUBBLES__PASSWORD`, a BlueBubbles server on the owner's Mac, let agents the person picks find, read and send iMessages; every send asks. See `docs/imessage.md`. |
| The office | Chat (Campfire), wiki (Outline), code (Forgejo), CRM (Twenty) and vault (Passbolt), beside the app in every install. Each agent's part switches on with its key: `CAMPFIRE__ADMIN_*`, `WIKI__API_KEY`, `CRM__API_KEY`, `PASSBOLT__PRIVATE_KEY` and `PASSBOLT__PASSPHRASE`. The wiki and CRM keys are one person's: `OFFICE__OWNER_EMAIL`, only whose workspaces use them; unset, none does. See `docs/office.md`. |
| Concourse | Optional. `CONCOURSE__ORIGIN` and `CONCOURSE__TOKEN_URL` name an agent network. An agent joins one or more of its organizations from its settings, and an owner of each approves it. |
| Google app | Optional. `CONNECTORS__GOOGLE__CLIENT_ID` and `CONNECTORS__GOOGLE__CLIENT_SECRET` for the Gmail, Calendar, Drive and Docs connectors. Without them, each person brings their own. See `docs/connectors.md`. |
| Slack app | Optional. `CONNECTORS__SLACK__CLIENT_ID` and `CONNECTORS__SLACK__CLIENT_SECRET` enable one-click **Connect Slack** (search, read and send messages, including private channels and direct messages; sends ask first) on `/setup` and in Connections. Create your own Slack app at `https://api.slack.com/apps` from `config/slack/app_manifest.yml` with redirect URL `<APP__URL>/connectors/callback` (and turn on public distribution if other Slack workspaces will connect), then set those two keys; without them, each person brings their own Slack app. See `docs/connectors.md`. |
| Notifications | Optional. `WEB_PUSH__PUBLIC_KEY`, `WEB_PUSH__PRIVATE_KEY` and `WEB_PUSH__SUBJECT`. See `docs/deployments.md`. |

## Signing in

One OpenID Connect provider is the only way in; the app stores no passwords.
It keys people by the provider's `sub`, never their email. Anyone whose email
the provider verified is admitted. Sessions
last 30 days from the last visit. If the provider can't be reached, nobody new
signs in, and people already signed in keep working.

| Setting | What |
|---|---|
| `OIDC__ISSUER` | The provider's issuer address; discovery is used. |
| `OIDC__CLIENT_ID`, `OIDC__CLIENT_SECRET` | The client you registered there. |
| `OIDC__CALLBACK_URI` | The redirect address you registered. Its path must stay `/auth/ajent/callback`. Defaults to `APP__URL` plus that path. |
| `OIDC__NAME` | The provider's name on the sign-in page. |
| `APP__NATIVE_SIGN_IN_SCHEME` | The iPhone app's own URL scheme, where its sign-in sheet returns (`ios/TESTFLIGHT.md`). |

The provider must offer discovery, an RS256 ID token, PKCE (S256), the
`openid email profile` scopes and `email_verified`. With no client, the sign-in
route does not exist and nobody can get in. No header, address or origin ever
identifies anyone (`test/integration/forged_identity_test.rb`).

Signing out ends the session at the provider too, through its
`end_session_endpoint` (OIDC RP-Initiated Logout), returning to `APP__URL`. It
sends the ID token from sign-in, or, for a session without one, the client id.
The provider must accept that return address for this client. In the iPhone
app, sign-out ends only the app's session: the provider's is in the sheet.

The iPhone app signs in through the same provider in a browser sheet, since
providers such as Google refuse an app's own web view, then trades a
one-time code for its session (`docs/design.md`, "Signing in on the phone").

Starting in April 2027, [Apple requires](https://developer.apple.com/news/?id=k1mtkt1k)
the iOS 27 and watchOS 27 SDKs or later for App Store Connect uploads. This is
a build SDK requirement, not a change to the minimum supported OS versions.

## Test

```shell
bin/ci
```

This runs the SQLite checklist: RuboCop, bundler-audit, the importmap audit,
Brakeman, the Rails and browser tests, a seeds replant and a production boot.
Tests cannot reach external services. One file:
`bin/rails test test/models/agent_test.rb`.
The tests need gitleaks 8.30.1 on the `PATH` (`bin/gitleaks-check` pins it).

`bin/ci postgresql` runs the suite on PostgreSQL. It needs `DATABASE_URL`
pointing at a disposable test database and
`SCHEMA=db/postgresql_ci_schema.rb`; it migrates that database, then runs the
full `bin/rails test` suite. On GitHub, CI runs the Rails tests and the
browser tests on every pull request.

## Installs and images

This repository deploys nothing. An install runs two images built from one
commit: the app and an agent's computer. Build your own with `bin/build`
(set `CORE_IMAGE` to your registry and repository); it builds and checks
`<CORE_IMAGE>:<sha>` and `<CORE_IMAGE>-agent:<sha>`, and `bin/push` checks
them again and pushes them. Published images
(`ghcr.io/ajaynomics/lanyard` and `-agent`) exist for v0.3.0 and earlier
only. An install builds `FROM` the first, pins the second in `PI_DURABLE__COMPUTER_IMAGE`, keeps its own
settings, credentials and Kamal destinations, and deploys with
`bin/kamal deploy -d <destination>`. Updating means changing the commit.
[docs/deployments.md](docs/deployments.md) is the full guide, and
`ops/backup/README.md` covers nightly backups and restoring them.

The agent sidecar, its processes, tokens, retained state and the limits of what
it isolates are in [docs/agent.md](docs/agent.md).

## Security notes

- Report a vulnerability privately, as [SECURITY.md](SECURITY.md) explains.

## Contributing

Issues and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) is
one page; [AGENTS.md](AGENTS.md) is the guide for coding agents and the people
driving them. Report a vulnerability privately, as
[SECURITY.md](SECURITY.md) explains.

## License

MIT. See [LICENSE](LICENSE).
