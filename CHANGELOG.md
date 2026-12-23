# Changelog

Notes for earlier releases are on the GitHub releases page.

## Unreleased

Changes since 0.6.0. No version has been cut from them yet.

### New

- **Slack.** A person connects Slack as themselves, and their agent finds, reads
  and sends their messages, direct messages included. Each message asks first,
  until they answer Always. It needs a Slack app of your own, made from
  `config/slack/app_manifest.yml` (`docs/connectors.md`).
- **Google in one sign-in.** Gmail, Calendar and Drive connect together, and only
  those the person allows at Google.
- **A setup page.** After signing up, `/setup` offers Google, Slack and the
  person's own Claude plan, API key or AI gateway in one place, each optional.
- **Sign-up on one screen**, where `APP__SIGN_UP_CARD` is on.
- **Voicemail on Telnyx.** A call to an agent's Telnyx number can leave a message,
  which reaches its thread written out (`docs/phone.md`).
- **boxd for self-serve workspaces** (`PI_DURABLE__SELF_SERVE_BOXD`), and
  `bin/rails computers:switch_to_boxd` moves chosen agents from Sprites.
- **Ask before anyone new.** From the time in `APP__NEW_RECIPIENTS_ASK_SINCE`, a
  new sign-up is asked before the first email, text, call or invitation to
  someone they haven't said yes to.
- **Telnyx settings.** `TELNYX__ONLY` keeps new self-serve agents off voip.ms, and
  `TELNYX__TEXTS_OFF` holds texts until the carriers approve your numbers.

### Changed

- Claude Opus 5.6 is the default model, and Opus and Sonnet 5.6 are on the picker.
- An AI gateway's address may have a path. Saving one sends it a short real
  message first, and says why if the gateway refuses the key.
- With **Show assistant work** off, a thread shows none of an agent's steps.
  `bin/rails users:hide_work` with `CONFIRM=yes` turns it off for everyone
  already here.
- A reply that failed or was cut short says so, and still says so on a reload.
- While a mail server refuses the install, mail waits and is tried once an hour,
  and an alarm that was missed is mailed late, saying so.
- One Gmail message that can't be read no longer holds up those behind it.
- Claude summarises a long thread later, at 458,752 tokens where the model holds
  that many, and at 300,000 for Opus 5.6 on a Claude plan. On a person's or a
  workspace's own plan, key or gateway it stays at 180,000.

### Upgrading

- **Back up your database before upgrading**
  ([how to restore it](ops/backup/README.md#putting-a-backup-live)). There are
  three new migrations.
- **If you text through Telnyx, run `bin/rails telnyx:register`**, first as it is
  to see what it would do, then with `CONFIRM=yes`. Until a number is registered
  to your approved campaign, its agent sends no texts from it.

## 0.6.0

There is no 0.5.0. This release has everything since 0.4.0.

### New

- **Texts through Telnyx.** An agent's number can be on Telnyx as well as
  voip.ms (`TELNYX__*`). `bin/rails telnyx:profiles` gives each number in the
  pool its own messaging profile, and `bin/rails telnyx:campaign_payload`
  prints a 10DLC filing in the app's own words. Telnyx numbers place no calls
  yet (`docs/phone.md`).
- **Consent for texts.** A person agrees to texts in one optional box, unticked
  by default. An agent's first text to someone new needs its owner to confirm
  that they agreed, and says whose assistant is texting and how to stop.
- **Hand an agent on.** An agent's owner can assign it to one other person, who
  can make it their own. It then stops using the giver's own accounts.
- **Agents change their own settings.** An agent can change its title, time
  zone, model and thinking level when asked. Its owner approves each change.
- **Published pages.** An agent can publish a page at a link anyone can open,
  and gets what people answer there.
- **Skills an agent keeps.** An agent can save a skill it has worked out, and
  archive one it no longer needs.
- **Work in the background.** An agent can leave a command running for up to an
  hour while it carries on (not in a self-serve workspace), and can start light
  research helpers that only read.
- **Reading the web and files.** An agent can fetch a web page as text, and
  search the files on its computer.
- **Computers on boxd.** An operator can put one agent's computer on a boxd
  machine (`BOXD_API_KEY`, `docs/computers.md`).
- **Headless delivery.** For an owner who never opens the app, an agent's
  routines and alarms can report by text or email (`APP__DELIVERY`).
- **If I miss something.** Each person picks whether a card they missed is
  texted, emailed or left in the app.
- **Self-serve calls.** Where voice is set up, a self-serve workspace's agents
  can place calls, up to 120 minutes each a month.
- **Waitlist.** On an install with an access list, anyone it turns away goes on
  a waitlist that an admin reads at `/admin/waitlist`.
- **Connectors.** Slack works through your own Slack app
  (`CONNECTORS__SLACK__*`), and Google Chat through your own Google app. An
  agent can move files in Google Drive and make folders there.
- **Export by text.** A workspace's owner can text EXPORT to an agent's number.
  The zip now lists the workspace's contacts.

### Changed

- **Nothing is masked any more.** Agents read messages, codes and tool results
  whole, and error reports go to your own tracker as its library sends them.
  0.4.0 hid some of these. Saved passwords are still filled in without the
  agent seeing them.
- **Approve everything covers more.** Saved passwords and keys, routines and
  most deletions no longer ask there. Messages outside the workspace, invites
  and payments still do.
- When someone leaves a workspace, the connectors they added there are switched
  off, and the page says why.
- Several tool calls made at once show as one group in the thread.
- A text too long for one SMS goes as one MMS, not several texts.
- Queued mail is never dropped quietly: it waits, or says that it failed.
- An agent's computer is refreshed in place, its files kept, and stops when it
  is switched off or the conversation is archived.
- The nightly backup no longer stops the agent sidecar.
- Terms and Privacy pages read your own files, from `APP__LEGAL_DIR`.
- No Google OAuth client values ship in the source.

### Removed

- Google Drive's file picker, the private username word list, the notice about
  an old computer image, and the settings listed below.

### Upgrading

- **Back up your database before upgrading**
  ([how to restore it](ops/backup/README.md#putting-a-backup-live)).
  This release adds 37 database migrations.
- **Build your own images** with `bin/build`, then push them with `bin/push`,
  which is now a step of its own. Keep the app and computer images on the same
  release.
- **Replace these settings:**
  - `APP__APPROVE_EVERYTHING=true` is now `APP__APPROVALS=everything`.
  - `APP__LEGAL_PAGES` is now `APP__LEGAL_DIR`, a folder of your own files.
  - `APP__WEB_PUSH_ICON` is gone: notifications follow `APP__ICON`.
  - `SPRITES_IMAGE` is now `PI_DURABLE__COMPUTER_IMAGE` alone.
- **These settings do nothing now, so check you don't rely on one:**
  `APP__OWNER_APPROVAL_AGENTS`, `APP__INSIDE_CONCOURSE_NETWORKS`,
  `APP__DISABLED_TOOLS`, `APP__ASKS_EVERY`, `APP__CRM`, `MAIL__ALARMS_FROM`,
  `MAIL__ATTACHMENT_LIMIT_MB`, `MAIL__ATTACHMENTS_LIMIT_MB`,
  `MXROUTE__CALDAV_URL`, `CONNECTORS__GOOGLE__PICKER_API_KEY`,
  `PI_DURABLE__COMPUTER_IMAGE_FLOOR`, `RYBBIT__REPLAY_MASKING`,
  `USERNAMES__DICTIONARY_*`, and the sidecar's `AGENT_CONFIG`,
  `AGENT_COMPACT_AT_TOKENS`, `AGENT_MAX_REQUESTS`, `AGENT_REQUEST_IDLE_MS` and
  `SPRITES_IDLE_MS`. `APP__DISABLED_TOOLS` and `APP__ASKS_EVERY` limited what
  agents may do: set that on each workspace and agent instead.
- **Copy the agent role's health check** from `config/deploy.example.yml`
  (`/rails/bin/agent-booted`), or a deploy can wait on a store the old container
  still holds.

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
