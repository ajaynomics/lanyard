# Changelog

Notes for earlier releases are on the GitHub releases page.

## 0.4.0

### New

- **Sign-up on an open install.** Anyone the sign-in provider verifies can
  make their own workspace, with a starter agent. An install can ask for a
  mobile number at sign-up (`APP__SIGN_UP_CARD`) and give every new agent a
  computer (`APP__STARTER_COMPUTER`). It can also cap each self-serve
  workspace (one made by sign-up, or made from another self-serve
  workspace): how many agents it has (`APP__SELF_SERVE_AGENT_LIMIT`; admins
  aren't held to it) and how many new email addresses and phone numbers it
  can reach a day, in UTC, calendar-invite guests included
  (`APP__SELF_SERVE_DAILY_NEW_RECIPIENTS`).
- **Your own model account.** A person, a workspace or a single agent can sign
  in to its own Claude or ChatGPT plan, or add its own API key. An agent's
  requests then go on that account, never the install's.
- **Model limits.** `PI_DURABLE__MODEL_LIMITS` caps how hard each model may
  think, for the install, a workspace, an agent or a person. A model limited
  to "off" can't be chosen; an agent already on it keeps it, with thinking
  off. An install-wide "off" doesn't apply when the agent runs on its own
  account or key, or on its workspace's or the workspace owner's; every
  other limit still does.
- **Texts.** An agent can have its own number, ordered from voip.ms near its
  person (`VOIPMS__ORDER`). A long reply goes as several texts of up to 160
  characters each (70 when a text needs special characters), split between
  sentences. STOP, START and HELP (also ARRET, AIDE and INFO) are answered.
- **Mail.** Mail that names an agent goes to that agent. Plus-addressing works
  (`her+anything@`). Mail that names no agent bounces, and admins see it.
- **Screen link.** An agent can send its person a link to its computer's screen
  that works for ten minutes.
- **Usernames and agent pages.** Each person picks a username, and each agent
  has its own page at `/:username/agents/:handle`. An install can check names
  against a private word list (`USERNAMES__DICTIONARY_PATH`).
- **Export.** A workspace's owner can download everything as a zip, from a link
  that lasts 24 hours (`docs/export.md`).
- **Connectors.** Gmail can archive threads. Google Drive has a file picker.
  An agent can pin a Telegram message its bot sent.
- **Computers.** A Sprite can be reached through the Sprites platform's own
  connection (`SPRITES_RELAY=connect`). A computer that can't be made or
  started says why in the log. `PI_DURABLE__COMPUTER_IMAGE_FLOOR` tells
  owners when an agent's computer runs an image that is too old.
- **PostgreSQL in production** is an option (`DATABASE_STORE__*`). SQLite stays
  the default.
- **Encryption at rest.** Message bodies are encrypted by a background
  job after the upgrade. Keys come from `ACTIVE_RECORD_ENCRYPTION__*`, or are
  derived from `secret_key_base`.

### Changed

- The sign-in page names the provider from `OIDC__NAME`, which now defaults
  to "SSO". Help text uses `APP__SUPPORT_ADDRESS`, which
  defaults to `support@example.com`.
- The reply to HELP starts with the install's name (`APP__NAME`).
- The error pages show the install's own icon.
- The job role runs as one process that restarts itself between jobs when it
  passes its memory limit.
- Printing a setting never shows a secret's value.

### Upgrading

- **Back up first.** This release adds 63 database migrations.
- **Build your own images.** None are published for 0.4.0. Run `bin/build`
  from this release's commit, then point the app and `SPRITES_IMAGE` at the
  two images it pushes.
- **Set `OIDC__NAME` and `APP__SUPPORT_ADDRESS`**, or your sign-in button and
  help text change to the new defaults.
- Read `.env.example` for the new optional settings. Every one is off or blank
  by default.
- Keep the app and computer images on the same release.
