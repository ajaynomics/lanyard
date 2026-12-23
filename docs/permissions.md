# Permissions

An agent's **Permissions** page has four independent switches under
**Sending approvals**:

- **Ask before every email** (`send_email`).
- **Ask before every text message** (`send_text`).
- **Ask before every iMessage** (`imessage_send`).
- **Ask before every Concourse send**: a new task or continuation (`concourse_send`),
  or an answer to a linked inbound task (`concourse_reply`). Each card shows the resolved
  peer, network and exact text, and lets you allow it only once. If the route changes,
  nothing is sent. The rule also applies in code mode and to helpers. Incoming mail
  and the app's automatic notices about a paused or dropped task are unchanged.

The switches start off for all agents. On asks the person to allow or deny
each call, even where the install allows or approves everything
(`APP__APPROVALS=allow` or `everything`). A send's card shows the exact
recipients and words, and offers **Allow once** and **Deny**. It does not offer
or accept an **Always** while any applicable send switch is on. Email to an
admitted person asks too. An attached file's name and size appear on the
card; changing its bytes before sending voids that approval and asks again.

An old **Always** answer stays in the list, marked **not used** while its
switch is on. Turning every applicable switch off restores the tool's normal
rules, including applicable grants. Off does not mean automatic: iMessage
normally still asks every time, and email to people outside the install
normally asks first. The switches are checked when a call starts; they do
not recall a send already allowed or started.

In a self-serve workspace the page is a plain list instead, linked from the
agent's own page (not the sidebar): each **Always** in words ("Email anyone",
"Email robin@example.com", "Text (416) 555-0199", any other kind "Something
else, always"), since when, with **Ask me first** to remove it. It has no
switches and grants nothing; only answering a card does.

## Workspace tool switches

Under **Tool switches** on a workspace's page, its owner can ask before every
send of one of the four kinds above (`concourse_send` covers
`concourse_reply` too) or turn off named tools for all its agents. These
switches govern Rails tools, not sidecar abilities such as web search. The
workspace's lists start empty.

A tool is off or asks every time if any level says so. An agent cannot undo
its workspace's switch, and a locked switch names the workspace. The
agent's **Tools** page also switches `send_email` off for that agent alone
when it can send mail. These switches don't change the approval policy below.

### Self-serve workspace limits

Anyone with an email the provider verified can sign in. Someone not invited to a
shared workspace starts in a self-serve workspace of their own. Everyone
else's workspace is ordinary, and a workspace keeps what it started as.
Each starts with the install's starter agent, at the next free address
(`assistant-2@`, say); elsewhere the starter is made once per install.

Self-serve agents can place calls only where the install has voice set up
(`VOICE__ENABLED`, below and in [phone.md](phone.md#calling-out)). Each
assistant has 120 outbound minutes per UTC month; each call is granted what
is left, at most 20 minutes, and hangs up there. Calls are outbound only:
a call to the agent's number still goes to voicemail.
Their agents get a computer at birth like any other, but only a Sprite, never
a shell on a machine of the install's, and it sleeps after 15 minutes idle.
Other workspaces keep their usual permissions.

A workspace made from a self-serve workspace, with **New workspace** or an
agent's `make_workspace`, is self-serve too. One made from an ordinary
workspace stays ordinary, even by someone who owns a self-serve one: that
workspace's owner let them in.

No agent moves into a self-serve workspace, from its Move page or through
`move_agent`. An agent moves out of one as from any other.

`APP__SELF_SERVE_AGENT_LIMIT` caps how many agents a self-serve workspace has.
At the limit, making another, by New agent, from a reply or by an agent, is
refused: New agent shows a page saying how to ask for another (the
`agents.limit` locale keys), and an agent is told the limit; removing one
makes room. An admin has no limit. Blank (the
default) sets no limit. It must be at least 1, since a new self-serve person
gets a starter agent at sign-in.

`APP__SELF_SERVE_DAILY_NEW_RECIPIENTS` caps the total new recipients for
`send_email`, `send_text`, `place_call`, `concourse_send`, Slack messages and calendar invitations across
all agents in a self-serve workspace. It resets at midnight UTC. To, Cc and
Bcc count; repeats to known recipients don't. A reply counts as any first
send does, even to someone who wrote first. On Concourse each address
counts, the workspace's own organization's too; `concourse_reply`, an answer
on a task another agent sent, doesn't. If a message would exceed the allowance,
none of it is sent. An event whose invitation is over the limit is still saved, and the
agent is told nobody was emailed.

A recipient counts when the app attempts delivery, even if it can't confirm
that the message arrived. The app remembers earlier attempts even with the
limit off. Blank (the default) does not restrict sends; zero allows only
known recipients. The ordinary approval checks still apply.

`APP__SELF_SERVE_MONTHLY_COST_CENTS` caps a self-serve workspace's spend
each calendar month, in UTC: its model spend, from the cost estimates on the
Usage page, plus its calls at what voip.ms bills: `outbound_rates` in
`config/voice.yml`, by the dialled number's country ($0.010 a minute to the
US, $0.009 to Canada), in 6-second steps. A call runs to its transcript's
last line; a call still under way counts toward the ceiling once its
transcript arrives. A self-serve call to a country with no rate, a US
territory or another +1 country included, is refused. At or over it, no message reaches the workspace's agents: each
one sent is refused, not held, and the thread says the monthly spending
limit is reached. The agent's next model request or tool call is refused
too, whatever started its run, so a run under way stops at its next step.
The cost of a run is recorded when the run ends, so the run that crosses the
ceiling can take spend past it. Nothing is stored: the new month frees the
agents with nothing to undo, and a person's own Pause and Resume are
unchanged. Blank (the default) sets no ceiling; a set value is at least 1.

#### Channels and connectors

Email, texts, calls and Slack messages are a self-serve workspace's only ways to send to people,
and Concourse in a shared one (below); Google Calendar's events can email
their guests. Anything else that
sends to people is not available, even if it was set up
before: the agent never gets its tools, and the page where a person would set
it up says so or refuses.

| Channel or connector | Self-serve | Why |
|---|---|---|
| Email (`send_email`), texts (`send_text`) | Available | Capped by the daily limit above. |
| Calls (`place_call`) | Available where the install has voice set up, outbound only, to the US and Canada | Each new number counts against the daily limit above. 120 minutes per assistant per UTC month, at most 20 a call, then refused until the 1st with the monthly limit's message; calls also count toward the monthly ceiling at cost. Calls go out only from the agent's own number. |
| Phone number settings (`phone_number_settings`, `change_phone_number_settings`) | Not available | They would read and change every number on the install's voip.ms account. Nobody sets an agent's number by hand; only the install gives one. |
| CalDAV calendar | Available | Invitations count against the daily limit. |
| Gmail, Gmail inbox | Read, draft, label, archive and move to Trash | Every tool but `send_message`, `send_draft` and `delete_draft`; signs in at the gallery's Gmail value (`gmail.modify`). A grant to an agent stays at `gmail.readonly` and `gmail.compose`, search only. Sending would be outside the cap. |
| iMessage | Not available | Sends texts outside the cap, from the install's own Mac. |
| Telegram | Not available | Sends to people outside the cap. |
| Campfire | Not available | Posts in the install's rooms; no bot is made for a new agent. |
| Concourse | In a shared workspace, where the install has its own caller (`CONCOURSE__INSTALL_CLIENT_ID`): its organization and the `concourse_` tools. Not in a personal one; never the browser join or `join_concourse`. | Each new `concourse_send` recipient counts against the daily limit. Joining any other organization would reach outside it. |
| `call_api_with_saved_key` | Not available | A saved key can call any API, a messaging one included. |
| Slack messages | Available where the install has its Slack app: find, read and send | `search_messages`, `read_conversation`, `list_conversations`, `open_conversation`, `get_user`, `send_message`, `schedule_message`. Each message asks its owner first, even one she asked for and whatever the install allows, until she answers Always. Each new conversation (a channel, a direct message or a group message) counts as one against the daily limit, before anything is sent. |
| Google Chat, Slack (its own MCP server), X, Linear, Notion, GitHub | Not available | Each posts, comments or messages as the person. |
| Google Calendar | Read, add and change events | `list_calendars`, `list_events`, `get_event`, `create_event`, `update_event`; signs in for the gallery's Calendar scope. Not `respond_to_event` or `delete_event`. Guests are emailed only when `send_updates` says so, and the person is asked first every time; those emails don't count against the daily limit. |
| Google Drive | Find, read, make, edit, rename and upload files | Every tool but `share_file`; signs in for the gallery's Drive scope, all of Drive. Sharing emails people outside the cap. |
| Clio Manage | Read only | Every tool but `create_calendar_entry`. |
| IMAP (headers only) | Available | Reads only. |
| DeepWiki | Available | Answers about public repositories; sends nothing. |
| Any other address, a command connector or an install connector | Not available | The app can't know what its tools do. |

A remote server's own read-only labels are not trusted: the list of allowed
connectors and tools is the app's (`McpServer::SelfServe`).

### One-time setup tool settings

A protected operator can prepare one **Enable setup tools** card for one agent.
The card appears in **Needs you** in the web and phone app, and only the
workspace's owner hears of it: by a push notification with no buttons (a tap
opens the card), and by email linking to the card through the sign-in, as any
approval is mailed (`Push::Audience#mails?`). Never by text, and neither the
notification nor the email can answer it. It lists the agent's workspace and the four switches:
Make workspace, Make agent, Move agent and Invite to workspace.

Only that workspace's current owner, signed in with their own verified email,
can choose **Allow once**. A shared owner-account sign-in, Watch, install
approval policy or answer to a question cannot allow it. The job rechecks the
exact install, owner, agent, settings and restrictions, and saves all four
switches or none. The completed card records the approver and the before and
after lists. This does not run or approve any of the four tools.

## A workspace's approval policy

Each workspace has an **Approvals** row on its page (#226,
`Workspace::ApprovalPolicy`). Only its owner sees the choice and changes it,
a personal workspace's too; members read which policy applies, and anyone
else finds no such workspace. There are three choices, none stricter than
the normal policy: an owner may loosen their own workspace, or leave it to
the install.

- **Install's default** (blank, `workspaces.approval_policy` null): the
  install's setting, as before workspaces chose. `APP__APPROVALS=everything`
  is **Approve everything**; `APP__APPROVALS=allow` allows every
  call except what asks every time; `ask`, the default, asks every call that
  asks for approval, unless the person answered **Always**. Only an install
  chooses that last one; no workspace's owner can.
- **Ask before what reaches other people**, the normal policy: a call asks
  first when its tool reaches another person or account (`Tool.reaches_others`:
  email, texts, iMessage, Campfire, Concourse, calendar guests, a saved-key
  API call, a saved-password sign-in), and before it removes a routine.
  **Always** still covers what it covered. Anything else that would ask runs
  at once, except what asks every time. Own-instruction approval is separate.
- **Approve everything**: calls run without cards unless they always ask under
  the rules below.

In a self-serve workspace, under any policy, what the owner asks for herself
runs at once with no card, sends included: words she typed in the app in her
own signed-in session, a text from her confirmed phone, or mail from her
address that the receiving server authenticated (`MAIL__AUTHSERV_ID`). It
holds for that run until anything else comes in, from anyone. A stranger's
text or mail, or anything else that starts a run, still asks as above, by
card and by YES with a code to her confirmed phone. Payments and what asks
every time, or even where everything is approved, still ask when she asked.

Someone who signed up at or after `APP__NEW_RECIPIENTS_ASK_SINCE` is also asked
before the first `send_email`, `send_text`, `place_call` or `calendar_save_event`
invitation to anyone new, even when she asked for it (`Workspace::NewRecipients`).
One new address in To, Cc or Bcc is enough. Only a person's yes makes someone
known, to that tool: a call she allowed, by any assistant in her office, or an
**Always**. That they wrote first, or were once written to without a card,
doesn't. People in her office are never new. A text to someone who never texted
the assistant still asks each time. Blank (the default), nobody is asked this,
and accounts from before the time never are; moving the time back covers them.

Under every policy, what asks even where everything is approved still asks
(`Tool.asks` with `even_approving_everything:`, `McpServer::Google::EVERY_TIME`,
the send switches above, a connector set to ask before every write). Tools
that normally honour an exact-recipient grant still honour it unless a send
switch takes priority. Questions still wait. The agent's Permissions page
says which policy it follows and whose it is.

Payments, requests for sign-ins (in the app or via an outside link) and
saved-password sign-ins still ask under every policy. Payments are answered in Link.
A saved-key API call shows a card under every policy until the person answers
**Always** for that key. For a normal saved-password fill, only the current
workspace owner in their own verified session can grant **Always** for one
agent, shared vault item and exact HTTPS origin. Revoke it under **Saved sign-in
grants** on the agent's **Permissions** page. Security questions and named
password boxes still ask every time. See [Passwords](passwords.md#what-the-agents-can-do).

An install that wants some workspaces stricter than its default sets
`APP__APPROVALS` for the rest, then has each
stricter workspace's owner choose on its page, or an operator set it once
after deploy:

```shell
bin/rails runner 'Workspace.find(ID).update!(approval_policy: "others")'
```

`ID` is the workspace's id, from its page's address. A new workspace starts
on the install's default.

## Recent approval changes

In an agent's **Permissions**, the ten most recent changes show who saved them,
what the setting was before and after, and when. The list covers **Ask before
every email** for this agent and the approval policy for its current workspace.
Only people who can open that agent's settings can read it. A change to another
agent, or a change in another workspace this agent used to be in, doesn't appear.

Only successful changes made through these settings pages are recorded. An
unchanged, refused or failed save creates no entry. History starts with this
feature; it does not recreate earlier changes or track console edits. Where
several people sign in as one owner, the history shows the verified sign-in
email rather than attributing the change to the owner.
Deleting an agent or an empty workspace removes its approval history.

## The agent's note to the approver

Every built-in tool that asks for approval takes one optional argument,
`note_to_approver` (at most 1,000 characters): what the agent wants the person
to know beside what it asks to do, such as their earlier words or questions
still open. The card shows it above the action, as "Note from <agent>", in
plain text with its line breaks, set apart from what is approved. It is taken
out before the tool runs, so it is never sent, saved or posted. It changes
nothing about whether a call asks or who an Always covers. The phone's sheet
for a card shows it too, as it is the same card; the Watch, notifications and
the Needs you list don't. A connector's tools don't take it. The note is stored
with the call's arguments, so the call's ledger digest covers it as it covers
every argument the sidecar sent. Allow binds the card the person saw, note
included: a run whose note differs from it is refused by that digest, and the
tool never acts.

## Always with exact recipients

Three tools can record an **Always** for exact recipients (#150,
`Tool.always_with_recipients`):

- The `send_email` card offers **Always with** each address in To, Cc and Bcc
  only while **Ask before every email** is off at every level. While any
  switch is on, the card won't save a new grant or honour an existing one.
- The `telegram_send` card offers **Always for this chat** and says which chat
  it covers ("Telegram chat -100…"). Its approval rules are unchanged.
  The `telegram_pin` card asks exactly as the send's does, with its own grant.

The person grants it from the card; nothing else makes one. An applicable grant
covers a call only if every recipient matches: an extra To, Cc or Bcc address,
or a different chat, brings the card back under the normal policy. Grants stay
listed and removable in **Permissions**, under **Ask before every email**, or
under Telegram on **Channels**.

An unanswered card stays for the person to allow or deny, even after its
switch is turned off. Turning a switch off does not send a waiting message.

Above every switch and policy: a member of the workspace who named another
agent as their only contact is never sent to by this one. The call is refused
before any card, even where the install approves everything, and the agent is
told whom to go through (`docs/contacts.md`).
New calls follow the restored rules; files on a waiting call still have to
arrive and still need fresh approval if their bytes change.

Asking every time doesn't add a tool or switch an unavailable or disabled
tool on. Campfire's rules and the connector's separate
[Ask before every write](connectors.md#ask-before-every-write) are unchanged.

## Settings

`change_settings` changes an agent's own title, time zone, thinking and
model, and its workspace owner's three notification kinds (Messages, Needs
you, Errors), when asked. It takes nothing else: an agent's name,
instructions, accounts and approvals are refused before anyone is asked.
It saves through the same models as the settings pages, so the same rules
hold: on the basic plan the model and thinking are fixed, as `/model` and
`/thinking` say. Every change waits on the owner's card, a self-serve
owner's own ask included. A model or a thinking level is paid for, so
changing either asks even where everything is approved; the rest run
unasked only there. Only the workspace's
owner answers, and there is no **Always**. The card shows each setting as
it is and as it would be. The answer says what each one was, so asking
again with that undoes it.

## Instructions

`change_yourself` asks before changing an agent's own instructions by default.
An install admin can choose **Ask** or **Don't ask** under **Own-instruction
approval** on Settings → Workspaces (the install), on a workspace's page, or
on an agent's Permissions page. The most specific explicit choice wins:
agent, then workspace, then install. An unset choice inherits, and every page
shows whether approval is required. **Don't ask** applies even under the
ordinary ask policy, to this tool and own instructions only.

When a call asks, the card offers **Allow once** and **Deny**. It lists the
removed lines, added lines, then the new text, each line whole and as plain
text. When the removed lines are more than half the old text, by characters,
it says "This removes a large part of the instructions.", and if the new text
is then longer than 1,000 characters it leaves the new text out: the added
lines are all of what is new. An old **Always** grant is not
used. Changing this setting does not settle a card that's already waiting.

Every proposal binds the saved text and revision, even when there is no card.
If the target, revision or access changes, ask for a new proposal:
**Allow once** never rebases it against the new text. A successful change
saves one revision, even if it is replayed. The revision keeps the tool call
and any approval. Pending cards from before this binding need a new proposal.

Prefer `edits`: a batch of 1–32 `{find, replace}` pairs, all against the same
saved instructions. Each `find` must match exactly once, even if matches
overlap. Two edits cannot touch the same character. An empty `replace`
deletes the match. Use `instructions` instead for a complete rewrite, not
alongside `edits`. A rewrite keeps the existing cleanup of generated identity
lines and workspace outer whitespace. Edits must already produce the exact
saved result with no cleanup. Text is limited to 32,768 characters per input
string and in the final result; edit text totals at most 65,536 characters.
A full rewrite still asks, whatever its size or content; nothing about it is
refused. History keeps every version, so any change can be undone. Above
12,000 characters the card and the call's result suggest deleting one line
for each line added; that warning does not block saving.
A small card can be allowed from the Watch; a longer one must be reviewed on
the phone.

## A workspace's shared instructions

A workspace has shared instructions that every one of its agents follows
beside its own (`docs/design/workspaces.md`). An agent proposes a change to them
through the same tool, `change_yourself` with `scope: "workspace"`, never a
tool of its own. That proposal always waits for the workspace's **owner**,
even where the install approves or allows everything or own-instruction approval
is off. It is never **Always**. Its card, "Change <workspace>'s shared instructions?", lists the
lines it removes, then the lines it adds, then the whole text, and says only
the owner can allow it. Every member sees the card; a member who is not the
owner who presses **Allow once** is refused and the card keeps waiting
(`Invocation::NotTheApprover`); any member may deny it. Changing the owner or
moving the agent invalidates the old proposal.

### Restore an approved revision

From **Review approved revisions**, a signed-in workspace member can review
the change for one of its agents' personal instructions. Only
the workspace owner can review or restore its shared instructions. Confirm
the preview within 15 minutes. If the target, current revision, or your
access changes, review it again. The same review cannot be used twice.

Restoring changes only the instructions and appends one revision. It records
both the original approval and who confirmed the restore. Only revisions
linked to a successful, human-approved instruction tool call in the same
scope are eligible. Unasked changes, older snapshots, direct edits, and
accepted member proposals without that approval link stay in history; none
is relabelled. Approval links from another workspace or an imported install
do not count. A revision keeps the fingerprint of the text its approval
covered, so it stays restorable after the call's own record is pruned.

## A workspace's tools

Six tools do through an agent what the workspace pages do, with the same
model methods (`Tool::WorkspaceCalls`): `list_workspaces`, `make_workspace`,
`rename_workspace`, `invite_to_workspace`, `change_workspace_member` (remove a
member, cancel an invitation or make a member the owner) and `move_agent`.
Each is picked one by one in an agent's Tools; no starter has them, so no
agent's tool count rises unless a person adds them. A catalogue tool can't be
looked up rather than carried yet, so each one picked counts towards the 64.

They act for the owner of the agent's workspace, and only she answers their
cards; anyone else's **Allow once** is refused, and any member may deny.
`make_workspace` and `rename_workspace` ask every time, never **Always**.
`invite_to_workspace`, `change_workspace_member` and `move_agent` change who
reaches what, so they ask even where the install approves or allows
everything. Denied, nothing changes.

Everyone in a workspace reads what its agent says, so an agent names only
what they all may know: in its person's own workspace, every workspace of
hers; in a shared one, that one alone. Any other name, or a change she could
not make on the pages (inviting to a workspace she doesn't own, moving an
agent of a workspace she doesn't own), is refused before any card. Only the
owner of a workspace sees its invitations through `list_workspaces`, and only
from her own workspace.

## Columns

The four send switches are non-null `agents.asks_every_*` booleans (default
off), applied by `Tool::AsksEverySend`. Agents and workspaces both have a
nullable `own_instruction_approval`; the install's choice lives in the shared
storage volume at `storage/own_instruction_approval` and is included in its
file backup. All choices start unset, including for existing agents. The old
agent flag stays in the database for rolling deploys but is not read by the
new release. Its Off meant follow the ordinary policy, not run unasked. The
model cannot set any of these choices through the tool.
