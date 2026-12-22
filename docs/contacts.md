# Who contacts whom in a workspace

Two rules a shared workspace keeps on its members page (`/workspaces/:id`),
for its own agents only. Another workspace's agents are not bound by them,
even when they write to the same people.

## Only one agent contacts a member

A member may name one of the workspace's agents under **Who contacts you**:
"Only this agent contacts me". From then on no other agent of the workspace
reaches them by address or number (`Workspace::Membership#sole_contact`):

- `send_email` to their email, in To, Cc or Bcc; `send_text` to their number;
  `imessage_send` to a chat with them alone; a Gmail connector's
  `send_message` to their email; `calendar_save_event` inviting them. Each is
  refused before anyone is asked, and again when an approved call would go,
  even where the install approves everything. The agent is told whom to go
  through: "Quinn hears only from Ada in Harbour, so nothing was sent. Go
  through Ada instead."
- A card waiting on the workspace's people is not mailed to them by another
  agent. Their devices still get its notification, and the card waits in the
  app, as for any member.

The named agent sends as before, under the usual approvals. Setting it back
to "Any of its agents" lifts the rule; deleting the agent does too.

The app knows a person by their email. **My mobile number** is the number
texts are checked against; the app knows no other number for a person.

Not covered: a Telegram message (a chat id names nobody's address), an
iMessage group chat (its people are only names here), a Gmail draft sent by
its id (`send_draft`), and Concourse. A Concourse task is addressed to an
agent's handle and carries only the calling agent, never a person it is
for, so mail "for" a member cannot be told from mail for the agent, and is
not rerouted.

## Contact routing

**Contact routing** lists outside contacts, each an email address or a
ten-digit number, with the agent that answers them
(`Workspace::ContactRoute`). Its owner adds and removes them; every member
sees the list.

Mail whose address names an agent goes to that agent, whoever sent it: a
route never takes it. A text from a routed number that voip.ms forwards to an
agent's address (`docs/phone.md`) still reaches the routed agent alone: the
address names the number's agent, not who answers the texter. A text through
the SMS callback goes to the agent whose number it was sent to. Mail from a
routed contact found in an agent's own inbox (`docs/email.md`, "Its inbox")
reaches the routed agent alone, unless it was also sent to an address at the
agents' mail domain: the catch-all gives that to the agent it names, so the
inbox's copy is not routed and stays with the inbox's agent. Sent to that
agent's own address, it arrives once, in its thread.
A routed message says so: "Sent to bo@…, the address of Bo; routed here by
the workspace's contact routing." The routed agent answers from its own
address or number.

Everyone who writes to an agent writes into its one thread. Someone outside the
workspace is sent its final words automatically only where everything still open
there is theirs (`Conversation::TheirsAlone`): every message with no finished
answer after it, and every helper, approval and workflow not yet reported and
answered. Only a reply with words that is marked as ended properly finishes
anything, though a run woken only by the agent's own routine or alarm that ends
properly with nothing to say leaves nothing open. Anything that can't be placed
in the thread counts as someone else's. An agent whose answer is held back is
told so, without its words (`AnswerHeldBackJob`). So while the owner's card waits, no one outside is answered
automatically; the agent can still write to them itself.

Routing follows the sender's address or number, which mail can forge; the
routed agent still treats it as untrusted mail, and anything it sends still
asks as usual. Mail found in a mailbox an agent only reads
(`docs/email.md`, "Read-only mailboxes"), or copied from its Gmail, stays
with that agent. Routing comes
after an agent's mail passes to the one that replaced it (`docs/email.md`,
"When one agent replaces another").
