# Saved sign-ins

The office's vault (`docs/office.md`) is the install's own Passbolt, run as a
Kamal accessory beside the app. People keep sign-ins there and share a folder
with one Passbolt user that every agent of the install uses. An agent can then
sign in to a site on its computer without anyone typing the password for it.

A shared workspace may have a Passbolt user of its own (below, "A
workspace's own user"), so its agents see only what is shared with it, never
the install's folders. An agent may have a user of its own too (below, "An
agent's own user"), so what it saves and reads is its own and Passbolt shows
its name. The first of the agent's own, its workspace's and the install's
shared user is the one it acts as, for every use of the vault: sign-ins, mail
and calendar passwords, a Telegram token, API keys and links for someone
outside (`DurableAssistants::Passbolt.connection_for`). Until an agent has a key and
passphrase from one of them, it has no saved-sign-in tools at all.

## What the agents can do

These tools use the install's password manager. Filling a saved password
requires a Sprite screen, including a screen retained beside an SSH computer.

| Tool | What it does |
|---|---|
| `list_saved_sign_ins` | Names and sites of what is shared with the agents. Never a password. |
| `sign_in_with_saved_password` | Fills one sign-in in the tab `visit_website` last opened, on the saved HTTPS origin only. It asks first unless the workspace approves everything or its owner allowed that exact sign-in for that agent and origin. The agent then presses the page's own button. The separate `security_question` step still matches the question to a saved answer and sends it. |
| `ask_for_sign_in` | Asks the person for a sign-in the agents lack. A form on the person's own page of the thread takes the username and password and saves them to the vault; the agent learns only that it was saved. |
| `ask_outside_for_sign_in` | Gets a one-time link for someone outside the install to type a sign-in straight into one empty entry (below, "From someone outside"). The person approves every one; the agent sends it on and learns only whether it was filled. |

Approval policies never skip these cards, but for one: under **Approve everything** a
saved password or saved key is used with no card. The fill
checks again that the workspace still approves everything, and refuses if not. On an ordinary saved-password card, the
current workspace owner, signed in with their own email the provider verified, can choose
**Always allow [agent] to fill [saved sign-in] on [HTTPS origin]**.
It covers one agent, one authenticated Passbolt account, one existing vault item
and one exact origin, including its port. It does not share the item or grant
new vault access. If the vault account cannot be confirmed, Always is not
offered. A member, a shared sign-in alias or a Watch cannot make or revoke a
grant. Revoke it on the agent's **Permissions** page. The app checks for
revocation before delivery, including on the first fill. Ownership changes
and agent moves remove the grant. Security questions, named password boxes and
requests to save a sign-in still ask every time. Older sidecars still ask once;
older screen images cannot fill.

**Security questions.** Save each one on the sign-in as a Passbolt custom
field: the question as the field's name, exactly as the site words it, and
the answer as its value. The step fills an answer only when the page's
question is the saved one, apart from case and spacing; otherwise it fills
nothing and tells the agent the page's question, so it can ask the person.
Just before typing it rechecks the question, the unambiguous answer field
and its form. A changed page is left untouched; ask to use the sign-in again.
It then sends the page's form as the site set it, leaving every box ticked
or not as it was. The answer is typed hidden and is never shown to the
model, the chat or a log. A site's address may be saved
as a bare domain (`example.com`): it means that site over https.

**Asking for one.** The form is the call's card, behind the person's sign-in,
like an approval: nobody else can answer it, and it lasts as long as any wait.
The password goes from that one request to the vault
(`Conversations::Invocations::SignInsController`), never to the model, the
database, the page or the log. It is saved as the agents' user, so it is
theirs: people do not see it in their own Passbolt unless the agents' user
shares it, and a name already saved is refused rather than duplicated. The
password goes to Passbolt on a command's standard input, never in its
arguments, which every account on the host can read (below).

How a sign-in reaches the page:

1. The model asks for a sign-in by name, which only locates a candidate.
2. Rails lists shared items without reading any password. It selects one
   unique name and gives the trusted sidecar the saved addresses, never the item ID.
   Rails keeps a private binding to the vault route, authenticated account,
   item ID, name and addresses.
   On an older sidecar, or with named password boxes, the person first
   approves or denies the call as before.
3. The sidecar checks the live tab that `visit_website` last opened
   successfully on the screen. The page or a frame in it must have the exact
   HTTPS origin of one of the saved addresses: scheme, host and port must
   match. A bare domain means HTTPS on the default port when no port is
   given. A subdomain or different port does not match by default. For
   example, an `https://idmsa.apple.com` frame inside
   `www.icloud.com` can use an entry for `https://idmsa.apple.com`. A missing,
   stale, unauthorized or wrong-origin tab reads no password. There is no
   fallback to the shell, a headless browser or another tab.
   If the installed fill helper answers with its old protocol, the call says
   “This computer's screen helpers are older than this app: have them updated.”
   A missing tab record alone does not mean the helper is old. If a screen
   visit fails as though no browser were running, the sidecar checks for that
   same old protocol before trying a headless read. A recognized old helper
   needs an update, not a visit in a different browser.
4. On a current sidecar, Rails receives a short-lived check for that call and
   verifies fresh metadata for the bound item. Only then does Rails check for
   an exact grant or Approve everything, or ask the person. Whether granted, approved once or unasked, the
   sidecar checks the same tab, document and frames again before redemption.
   It calls `POST /agent/sign_ins` within five minutes of clearance. Rails
   fetches fresh non-secret metadata by the bound item ID. Only if it still
   matches does Rails read the password by that same ID. The secret read
   checks the authenticated account before asking for the password, then
   checks the item ID and metadata again. Before handing back the password
   once, Rails rechecks the vault route and, for a grant-backed fill, the grant
   and its owner's current access. A switch to a fallback is refused even if
   its settings are identical.
   These are separate reads, not an atomic operation: a concurrent change
   can cause a secret to be read and then withheld. A vault error or a fetch
   past the 45-second limit leaves the approval unspent.
5. The sidecar passes the password to `agent/guest/fill.mjs` in the command's
   environment, through the screen relay as the browser's own user (#60).
   The script checks the same tab, document and origin again before typing.
   It brings that tab to the front and never submits. A sign-in a link
   opened in a new tab needs a fresh `visit_website` and approval. If the
   computer image cannot verify the tab, update it before using saved
   passwords; an older image does not receive them.

   It fills only fields a person can see and reach: not hidden, under
   `aria-hidden`, smaller than 2 pixels, clipped away or off the page. The
   username is the field before the password, preferring one marked for it.
   Without a password field (a username-first step, as Google's and Apple's)
   it fills only a field marked for the username (`autocomplete` username or
   email, `type=email`, or a name, id or label saying user, login or email),
   and otherwise refuses, saying there is no password field.

   Each value is typed through the browser's own input (DevTools'
   `Input.insertText`), into a box the script has just focused and whose
   old text it selected, so the value replaces it. The page gets the
   browser's trusted input events, as from a person; some pages enable their
   button only on those. A box is typed into only while it has the focus,
   and the focus is checked again after: a page that moves it stops the
   fill, which may then have filled some boxes, and the agent is told to
   look before sending. The focus stays on the password box.

   **An account box.** Some sites ask for an account number besides the
   username, as a bank's Account Number, User ID and Password. Save it in the
   entry's description as a line `Account: 12345` (the key in any case, the
   value trimmed; the first such line counts). Rails reads only that line,
   from the description Passbolt keeps encrypted with the password, and it
   goes to `fill.mjs` with the password, the same way. The account box is a
   field a person can see and reach, before the password on its form, never
   the username's, whose name, id, label, placeholder or `autocomplete` says
   account, firm, company or organisation, or a customer, client or member
   number; it is filled first. A page with one, when the entry has no account,
   is not filled at all: the agent is told to ask the person for it. An entry
   with an account on a page with no such box fills the username and password
   as before, and the agent is told the account was not needed. A field
   saying account is still the username when it is the only text box before
   the password.

   **Named password boxes.** A page that sets a password asks for it twice,
   a new password and a box to confirm it, and saves nothing until both
   match (setting an API password from a saved entry, say). The agent names
   each box by CSS selector in `password_fields` (up to four, `sign_in` step
   only). Then the password goes into those boxes alone: no username, no
   account. Each must be a visible `password`, `text`, `tel` or `number` box on
   the exact saved origin: number boxes switch to `password` before filling,
   `text`/`tel` fill only once shown as dots, which the fill puts back if the
   page removes them. A page that shows the value (6+ chars, or 6+ digits as a
   whole token) in its text or in another box a person can see, at once or
   after blur and a 1 s settle, is cleared and refused. The selectors stay with the
   call; the password does not. The same approval and
   preflight checks apply. A refusal names each box and why, per frame
   (by origin): missing, wrong type, read-only, hidden, or in another frame.
6. The model reads which fields were filled on which page.

**A sandboxed agent's own browser.** An install may map an agent to a
headless browser with `pi_durable.sandbox_browsers`. It can still browse
through the host's act helper, but it cannot receive a saved password or a
security answer. The agent must use the screen's `visit_website` tab for a
saved password.
The helper still supports opening pages and submitting forms with focus
(`visit_website`, `action: "submit"`). Its action surface reads no form
value back and refuses to read or type while a password box has focus.

The password, and the account, are never in the model's input, the tool's
result, the conversation, Rails' database or a log line (`test/integration/saved_sign_ins_test.rb`,
`agent/test/sign-in.test.mjs`).

**The limit.** The password is typed into a browser on the agent's own
computer, where the agent also has a shell. An agent set on it, by its own
mistake or a page's instructions, could read a filled field back. Share only
sign-ins it is acceptable for the agent to hold. Allow once only on the
page you expect; choose Always only if that agent may fill the exact saved
sign-in on that HTTPS origin without a new human check.

## From someone outside

Sometimes the sign-in belongs to someone outside the install: a client's
bank login, held by their lawyer, say. `ask_outside_for_sign_in` gets them a
link to type it straight into the vault, so it never passes through an
agent, an email or a chat (`SignInLink`, `Tool::AskOutsideForSignIn`).

1. Someone makes the entry in Passbolt first, with its name and site and no
   password, and shares it with the agents' user. A link fills only an entry
   that is empty: it never overwrites a saved password. To change one, empty
   it in Passbolt first, then ask again. Or the agent gives the sign-in's
   `site` with a name nothing has yet, and the link makes the entry, as
   `ask_for_sign_in` does. This is how the owner sets up a connector's
   sign-in from a text or an email (the secure form).
2. The agent names the entry. The person approves the exact call **every
   time**, never "Always", even where the install approves everything
   (`APP__APPROVALS=everything`): the link lets a stranger write into the vault.
3. Rails checks the entry is shared with that agent and still empty, makes
   the link, and gives the agent only the link and when it expires. The
   agent sends it on. The link is in the call's result, as any result is,
   so the agent can send it; the link's own table keeps only its token's
   digest.
4. The page shows a plain form: username, password, an optional account
   number, up to three security questions with their answers, and up to five
   files (10 MB in all). Opening it uses nothing up, since mail scanners fetch links before
   people do. The page has no script, keeps no copy (`no-store`) and sends no
   referrer.
5. The first submit uses the link up, then writes, inside that request:
   `passbolt-save fill` reads the sign-in on standard input, refuses an entry
   that has gained a password meanwhile, puts the account in the entry's
   encrypted description as a line `Account: ...` (the one the fill reads,
   above), and encrypts the secret again for everyone the entry is shared
   with. A second submit, from any browser, is refused, as is a used,
   expired or revoked link, each with a plain page. A write that fails says
   so; that link is used up, and the person sends a new one.
   Security answers go with it, as the entry's custom fields (the question
   in its metadata, the answer in its secret), which the security_question
   step reads; only a Passbolt v5 entry can hold them. Attached files go
   nowhere near the vault: they are sealed in the link's row (`files`,
   Active Record encryption) once the sign-in is saved, and never shown on
   any page.
6. The agent hears, in its thread, one of: filled, not filled (the write
   failed, or the person revoked it), or expired unused, with the names of
   any files. Never what was typed. `save_sign_in_file` puts one file on its
   computer, in `~/files`, as `telegram_file` does.

The link lasts 30 minutes and fills exactly one entry. Its card in the thread
says where it stands, and Revoke ends it while it is open. What the visitor
types never reaches the model, the database, a job's arguments, a log line or
a command's arguments (`test/integration/sign_in_links_test.rb`). An entry
whose type keeps its description unencrypted (Passbolt's old
password-only kind) takes no account: the write is refused rather than put
it in the clear.

Anyone holding the link can use it in that half hour, as with any emailed
link: send it only to the person meant to fill it, and revoke it if it went
astray.

## Calling an API with a saved key

`call_api_with_saved_key` is for a service with an API rather than a page to
sign in on. It is picked one by one in an agent's settings, never given: a
key acts in someone's account. It needs the password manager, not a computer.

- Save the key as a vault entry's **password**, and the API's host as its
  **address**: `api.cal.com` or `https://api.cal.com`. That host, over https,
  is the only one the entry can reach. An `http://` address reaches nothing.
- The agent names the entry and gives a method, a path on that host, and
  optionally query parameters, a JSON body and extra headers (an API version,
  say). It cannot set `Authorization`, `Host`, `Cookie` or
  `Proxy-Authorization`, or name another host.
- The first call with each key shows a card, even under **Allow everything**.
  Under **Approve everything** it runs without one. The person may answer **Always** for that key; a call with another
  key asks again.
- Rails reads the entry as the calling agent, so only an entry shared with
  that agent works, and sends exactly one request with the key as
  `Authorization: Bearer <key>`. Redirects are not followed.
- The model gets the status and the first 40 KB of the body. The key never
  reaches the agent's computer, the model, the ledger or a log. Should an API
  echo it, the answer shows `[the saved key]` instead
  (`test/integration/saved_key_api_calls_test.rb`).
- The request is `DurableAssistants::KeyedRequest`.

A saved sign-in can also open one calendar in another CalDAV account, such as
a shared iCloud calendar; [calendar](calendar.md#a-linked-calendar-from-another-account)
says how, and how the rest of that account stays out of reach.

A saved sign-in can also be the agent's own mail account, which it sends
from and reads; [email](email.md#its-own-mail-account) says how. Its address must
name the SMTP server, or nothing is sent or read, and the incoming server
must be that server or one beside it in the same domain.

A saved sign-in can also be the account on the agent's own calendar server,
in place of the install's; [calendar](calendar.md#its-own-calendar-server)
says how. Its address must name that server's host.

A sign-in one of these uses (its mail account, its calendar server or its
linked calendar) is the app's to use for the agent, never the agent's own:
`list_saved_sign_ins` leaves it out, and `sign_in_with_saved_password` and
`call_api_with_saved_key` refuse it, matched by name whatever its case, as
the sidecar's collection of the password does for a fill approved before.
Filled into the same host's webmail, a mailbox's password would send mail
around the forced Bcc and every approval.

## Adding it to an install

1. **The accessories.** `passbolt-db` and `passbolt` are in
   `config/deploy.example.yml`'s office, with the install's own host and
   address in its destination file. Passbolt stores its data in MariaDB, the database its
   image is set up for. Add `PASSBOLT_DB_PASSWORD` to `.kamal/secrets.<name>`.
   Route the address to the host as for the app; it is for people, and may
   sit behind the install's own sign-in page (Cloudflare Access, say). The
   app never uses it (below).

   ```shell
   bin/kamal accessory boot passbolt-db -d <name>
   bin/kamal accessory boot passbolt -d <name>
   ```

   Its keys and database live in named Docker volumes (`<service>_passbolt_gpg`,
   `_jwt` and `_mysql`), which start with the image's own
   ownership, so Passbolt can write them. The gpg volume holds the server's
   key: never delete it, or every person must set up again. (An install that
   used Kamal `directories:` instead must `chown 33:33` and `chmod 750` the
   gpg and jwt folders on the host before the first boot, and must never run
   `kamal accessory remove`, which deletes them.)

   If the first boot fails its health check, kamal-proxy never gets the
   route, and `kamal accessory reboot` then fails with "service not found".
   Remove the stopped container with `docker rm` on the host and run `boot`
   again.

2. **The first people, without mail.** Passbolt invites by email; the
   accessory sends none. Its own command line makes the invitation and prints
   the link instead:

   ```shell
   bin/kamal accessory exec passbolt -d <name> --reuse \
     "su -m -c '/usr/share/php/passbolt/bin/cake passbolt register_user -u you@example.com -f First -l Last -r admin' -s /bin/sh www-data"
   ```

   Open the link in a browser with Passbolt's extension installed and finish
   the setup there. The extension is how people add, change and share
   sign-ins: nothing in the app does it.

3. **The agents' user.** Register one more user the same way, with `-r user`
   and an address the install controls (for example `agents@example.com`).
   Open its link in a separate browser profile with the extension, choose a
   passphrase, and download the recovery kit: that file is the user's
   private key. Put the key and the passphrase in the install's vault and in
   `.kamal/secrets.<name>` as `PASSBOLT__PRIVATE_KEY` and
   `PASSBOLT__PASSPHRASE`. Then close that browser profile. Nobody signs in
   as the agents again. Kamal hands the key to the container on one line,
   its newlines escaped as `\n`; the app turns them back into newlines.
   Without a browser, go-passbolt's `helper.SetupAccount` can finish the
   user's setup from its link instead.

4. **The settings.** On web and job, add the two secrets, then deploy.
   `PASSBOLT__URL` can stay unset: the app then reaches the accessory's
   container inside the host, `http://<service>-passbolt`, over Kamal's
   Docker network. Set it only for a Passbolt somewhere else. Pin a `SPRITES_IMAGE` built
   from a commit that has `agent/guest/fill.mjs`.

5. **Sharing.** In Passbolt, share a folder with the agents' user. The agents
   see what is in it and nothing else; take a sign-in out of the folder to
   take it back. To check, in a console on the web role:

   ```ruby
   DurableAssistants::Passbolt.sign_ins(agent).map(&:name)
   ```

### A workspace's own user

Register a user for the workspace the same way as step 3 (an address such as
`household@example.com`) and keep its recovery kit and passphrase in the
install's vault. The workspace's owner then pastes the private key and its
passphrase on the workspace's page, under Saved sign-ins (`Workspaces::VaultUsersController`).
Both are encrypted in the database and never shown again; its members see only
that it has its own. Its agents then read and save as that user, unless one
has its own, and nothing they do reaches the install's shared user. Share the
workspace's sign-ins with that user in Passbolt. Remove it on the same page to
put the workspace back on the install's user. Without one, a workspace is on
the install's user exactly as before. A personal workspace has no page, so
this is for shared ones.

A workspace may have a Passbolt server of its own too. Its owner enters the
server's https address on the same page, with that server's user. Its agents
then read and save only there, each as its own user if it has one or else as
the workspace's, and never on the install's server. If the server is set but
no whole user is, every use refuses (`Passbolt::MissingVaultUser`) rather than
read the install's. Without one, the workspace's user is one on the install's
server.

The Go code that reads and saves (`passbolt-save/vaultdial`) checks each
connection's address as it is made, a redirect's included, and refuses this
machine and its private network as `McpServer::Address` does, so a server
whose name rebinds inside after Rails' check is refused too. Only the hosts
in `CONNECTORS__INTERNAL_HOSTS` and the install's own server are let through.

### An agent's own user

Register a user for the agent the same way as step 3 (`-r user`, an address
such as `jordan@example.com`), keep its recovery kit and passphrase in the
install's vault, and give them to the agent in a console on the web role:

```ruby
agent.update!(passbolt_private_key: File.read("recovery-kit.txt"), passbolt_passphrase: "...")
```

Both are encrypted in the database, and the agent then reads and saves as its
own user, before its workspace's or the shared one, which stay untouched for agents without one. A key without
its passphrase counts as none. Share sign-ins with agents through Passbolt
groups (one per team of agents, say); what an agent saves is its own until
someone shares it. Clear both columns to put the agent back on the shared
user. With every agent on its own user, the shared settings can go.

The web and job processes read a configured HTTPS Passbolt directly. The
Ruby client uses the same in-process Go/OpenPGP library as the release vault,
with a separate read entry point for saved sign-ins. It checks the server's
certificate and never follows redirects or falls back to a command. A list
or name lookup returns only names, addresses and IDs. Saved password fills
also use a metadata-only exact-item read; that path cannot request the
secret. No key, passphrase or decrypted vault response goes through a
child process for these HTTPS reads.

The internal HTTP accessory still uses `go-passbolt-cli` for listing and
other existing vault operations, including the separate security question
step. It cannot verify an exact item's metadata independently of its
secret, so ordinary password fills refuse this connection. Use an HTTPS
Passbolt connection for ordinary fills. Do not expose the HTTP route
outside the install's private network (`test/lib/passbolt_test.rb`).

The vault's client, key and address never go onto an agent's computer.
Only the sign-in it needs does, to fill the browser on the saved site
(`test/integration/saved_sign_ins_test.rb`).

**No secret in a command's arguments.** Every account on the host can read
any process's arguments (`/proc/<pid>/cmdline`); only its own user and root
can read its environment. go-passbolt-cli (0.5.3, the latest) takes a new
entry's password only as `--password` or `--secret-field`, read straight from
the flags. So a save goes through `passbolt-save` instead
(`passbolt-save/main.go`, a few lines on the go-passbolt library the CLI is
built on, compiled in its own stage of `Dockerfile` with its modules pinned
by `go.sum`): it reads `{"name", "uri", "username", "password"}` on standard
input and the address, key and passphrase from the same environment, and
prints the new entry's id. Its `fill` mode, for a link from someone outside,
reads `{"id", "username", "password", "account"}` the same way. The passphrase
and key stay in the environment as before. The app refuses to run `passbolt` with a secret flag
(`--password`, `-p`, `--secret-field`, `--userPassword`, `--userPrivateKey`,
`--totpToken`, `--mfaTotpToken`), so nothing slips back onto the command line.
On the existing HTTP command path, a password read from Passbolt returns on
the command's output, which the app does not log.

`test/lib/passbolt_process_boundary_test.rb` checks the Ruby-to-command boundary
on every CI run using a stand-in `passbolt` / `passbolt-save` fixture that
records its own `/proc/<pid>/cmdline`, `/proc/<pid>/environ` and standard input:
`save`, `fill`, `sign_in` and `sign_ins` keep passwords off argv and restrict
the child environment to the `unsetenv_others` allowlist. `passbolt-save`'s own
Go tests (`passbolt-save/main_test.go`) verify against an `httptest` Passbolt
server that `passbolt-save` encrypts and sends the password directly over HTTP
with no child exec carrying it.

The isolated HTTPS protocol test (`passbolt-save/release-vault/product_reader_test.go`)
generates throwaway OpenPGP keys and uses a TLS server bound to loopback,
running unconditionally during `go test ./...` and the `Dockerfile` build:

```sh
env -C passbolt-save CGO_ENABLED=1 go test -count=1 ./release-vault
```

This checks the read protocol without a real account or installation.
It does not replace a production-image or install-specific check.

## Not here

- Changing a saved sign-in from the app: people use Passbolt itself. A link
  from someone outside fills only an empty entry.
- Signing in without a screen (a local computer, or a helper agent).
- A page for an agent's own Passbolt user: it is set in a console.
- The vault the install's operators use for deploy secrets, even if it is
  also Passbolt. This is a separate one, for the agents alone.