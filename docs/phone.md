# Phone

An agent can have a phone number of its own and send texts from it with
`send_text`. The number is one of the install's voip.ms numbers (a "DID").
Texts to it, and its voicemail, reach the agent as email, through voip.ms's
own forwarding. Nothing comes in by webhook. voip.ms is the one provider,
with no layer for others. Calls and buying numbers from the app are not built.

In a self-serve workspace nobody sets an agent's number by hand, in its
Channels or otherwise, and its agents get no `phone_number_settings` or
`change_phone_number_settings`: with no voip.ms account of its own, they would
reach every number on the install's.

## Voice pilot

Off by default. Bind one agent and project in `.env.example`’s `VOICE__`
settings. Any caller reaches the agent: the gateway checks which number was
called. The dedicated `live.transport.incoming`
endpoint has no project ID in its payload: set `VOICE__WEBHOOK_PROJECT_ID` to the
project that issued its signing key; it must match `VOICE__PROJECT_ID`.
Vault entry: **OpenAI | Voice pilot webhook secret** (`VOICE__WEBHOOK_SECRET`). The
gateway's own entries,
**VoIP.ms | Voice gateway sub-account** and **Voice gateway | SIP login and TLS**, stay on
the gateway; the app never reads them. Inject them through Kamal
destination secrets (`docs/deployments.md`).
SIP numbers do not prove identity.

The offer must be answered within seconds. After verifying the delivery
signature and event shape, Rails checks the signed event's own `created_at`.
It ignores offers older than 30 seconds with a successful empty response so
they are not retried; it rejects invalid times and times more than five
seconds ahead. This local window allows brief delivery and clock skew without
treating a newly signed retry as a fresh call. Neither case records, queues,
accepts, or rejects a call at the provider.

Each current offer goes to a job, off the webhook. The job accepts it once through OpenAI's
Live API (`POST /v1/live/sessions/{id}/accept`), as the bound agent, on
`VOICE__MODEL` (default `gpt-live-1.1`). The call gets a short prompt
(`Agent::VoicePrompt`): the agent's name, title and owner, that it is a brief
phone call, what it can do, and its owner's instructions, cut to 4,000 characters.
If the same caller is still verified at answer time, the main instructions
say the app verified them as a workspace member. They include the member's
name as quoted data, never the number. A matched call also gets the agent's
own thread for context: its newest summary, cut to 1,000 characters, and up
to ten messages since, newest kept, within 1,500 in all. No other workspace's
thread is read.

The accept carries one GPT-Live startup message: say “Hi, [member name],
this is [agent name].” Then listen. The saved summary stays in the
separate, bounded thread context; it is not part of the greeting. Guests
still get “Hi, this is [agent name]. How can I help?” Reconnecting does not
send the opening again. The model is asked to speak in brief conversational
sentences, without labels, headings, list formatting, or Markdown. These
are instructions, not a guarantee of what someone hears.
After a successful accept, the existing log fields stay at
`opening_summary_sent=no` and `opening_summary_length=0`.

**Which calls get thread context.** A signed OpenAI offer proves delivery,
not who called. With no gateway key, all inbound calls are guests. To enable
recognition, give the web role `VOICE__CALLER_ASSERTION_SECRET`: exactly 64
lowercase ASCII hex characters, without whitespace, representing 32 dedicated
key bytes shared with the gateway. The job role does not need the key.

The gateway sets one `X-Durable-Caller` on the forwarded INVITE:
`v1.<unix-seconds>.<32 lowercase hex nonce>.<64 lowercase hex MAC>`. The MAC is
HMAC-SHA256 over these ASCII fields separated by LF, with no final LF:
`durable-caller-v1`, the timestamp, nonce, exact outgoing SIP Call-ID, the
configured project (the To URI user), and the caller as `+1` and ten digits.
The signed offer must carry one compatible From, To, Call-ID and assertion.
A missing, ambiguous, withheld, changed or expired field stays guest. Core
allows 60 seconds past and 5 seconds future and claims the nonce once with
the signed session, even if the caller does not match a member. Do not enable
the live key until the provider's field delivery has been verified.

Core uses the same `+1` canonical caller for the HMAC and the workspace
lookup. A number may be ten national digits or have a leading `1` or `+1`.
It accepts standard visual separators in supported SIP or TEL addresses,
and spaces between groups in stored numbers. It does not salvage digits
from malformed fields, foreign numbers, or arbitrary text.

`Agent::VoiceCall::Caller` resolves one admitted member in the bound agent's
workspace, or a stranger. It matches exactly one parseable saved number,
then checks admission. Core records the nonce digest and, on a match, the
original workspace and membership references. It never stores the caller's
number or raw assertion. A redelivery or later setting cannot upgrade a
stranger. Caller ID can still be faked upstream.

At answer and before private output, Core checks the original membership
again. A removed or changed row, changed scope, invalid number, ambiguity
or loss of admission withholds caller access. No schema changes are needed:
the old `reach` column stays for rollback but no longer grants access. An
older release sees offers made by this release as strangers, not as new
matches. Old matched rows with the signed references still work in either
version.

At intake, `Voice offer stage` distinguishes `verified`, `no_match`,
`ambiguous` and the fixed reasons an offer did not verify. At accept, the
log records the answer-time boolean and allowlisted tool names from the
actual session body, with distinct attempted, confirmed, refused and
uncertain outcomes. Parsed sideband function events log only `ask_agent`,
`end_call` or `unknown`; a relay decision or submission receipt is separate. No name,
number (including suffix), headers, keys, prompt, payload, tool arguments
or results, or transcript goes into these traces. A provider response or
report does not prove a model tool call or the words someone heard.

Core claims the offer before asking, so a replay or a second run asks nothing
more. A signed offer for no agent, or one that
conflicts with a recorded one is declined at once with SIP 603 and not kept.
With voice off or no `VOICE__API_KEY` (the install's OpenAI API key, from its
vault), nothing is sent. An accept that times out or gets a server
error is recorded `unknown` and never retried; a refusal is `failed`. Errors
name the HTTP status only.

### Ask the agent during a call

A verified caller gets `ask_agent` if `VOICE__BACKEND_MODEL` is set at
answer. Only the job that confirms the accept starts the listener, even
when there is no tool. It can relay only if that accept included
`ask_agent`. A later job can requeue an already captured report but cannot
attach or capture. On the same sideband as the transcript, the relay gives
the request to the agent's main chat without interrupting busy work. It
waits at most twenty seconds, never submits twice, and rechecks before
sending to chat or speaking its reply. A guest or caller from a different
workspace gets no tool.

Rails sends the current member as a separate voice principal on the private
submission. The agent's owner and agent still authorize the transport and
tools. With just one placed phone input, the sidecar asks Rails for the
bound member's current display name (if usable) and member or owner role
before building the system prompt. These are quoted data, not permissions.
At every actual send, including a resend, the sidecar rechecks the exact
submission, original call and member. If the label changed, or the check is
refused or unavailable, the send stops without falling back to written chat.
Only that single verified phone turn gets the spoken style instruction beside
the identity. Mixed turns still recheck the proof without adding either.
The app does not save the instruction or put the label in saved input,
diagnostics, or summaries.
A provider can still cache system context it receives. The member's ID,
phone number and email are not added to the model request.

The agent uses the same tools, connector scope, and approvals as in chat.
It can look up past or future dates or read an inbox if those tools are
available in chat. The relay grants nothing, reads no calendar itself and
does not substitute its own answer. If an action needs approval, the normal
approval card still applies. The voice wait may end before the chat turn
does.

Stop and drain voice work before switching relay revisions. Bring Rails and
the sidecar to the matching revision before reopening voice. The sidecar
requires a voice principal on the private submission route. The relay never
falls back to an ordinary send, queues a busy turn, or replays a request
after the call.

### End a verified call

Leave `VOICE__END_CALL_AGENT_ID` blank unless the install owner opts in the
specific voice agent. To enable it with an ordinary release, set it in both
the web and job environment for that release. Use the exact authorized agent
ID; don't derive it automatically from `VOICE__AGENT_ID` or it would follow
a future agent change. The IDs must match. Only that agent's verified calls
with a backend get `end_call`, alongside `ask_agent`.

The only tool argument is a reason: `caller_request` for an explicit request
to end the call, or `caller_goodbye` when the conversation is finished and the
caller said an unmistakable goodbye. In the second case the delegate judges
whether the conversation is finished, and Core also checks recent caller-side
speech fragments for a clear farewell. Silence, thanks alone, and the agent's
own goodbye don't count. New caller speech can stop that hang-up during the
wait. The tool never takes a session ID or hangs up a different call.

The application sends one fixed goodbye on the accepted call's sideband.
Only the matching `session.output_audio.fixture.played` event on that
connection starts the two-second wait. If playback fails or the event
doesn't arrive within ten seconds, Core abandons the hang-up and keeps
`ask_agent` available. A closed or replaced connection also stops the
hang-up. `played` means the provider mixer has drained; even with the wait,
it does not prove the caller heard it. Core rechecks the caller and agent
setting before claiming the hang-up.
The call records the fixed reason before its one hang-up request. That's a
once-only claim, not proof the provider ended the call. The reason record
contains no audio or transcript text. Core never retries the request.

### After a call

Raw words from new accepted calls go into an encrypted record owned by the
call's workspace. They are not conversation messages. The bound agent's
thread gets only a short summary or a fixed unavailable notice. A call placed
with `place_call` (below) makes no voice-call row and is not listened to.

- **Where it comes from.** OpenAI sends no webhook when a call ends, and its
  API has no transcript to fetch afterwards (only a stored recording's audio,
  which this app does not ask for): the only text of a call is the transcript
  fragments its "sideband" WebSocket sends while it runs (OpenAI's Telephony
  and SIP guide, "Attach your backend", and Managing GPT-Live sessions,
  "Transcript deltas"). They come without any transcription setting in the
  accept. So the job that accepts a call attaches at once to
  `wss://api.openai.com/v1/live/sessions/{id}/attach` with the same key and
  an HTTP/1.1 WebSocket upgrade, not HTTP/2's extended CONNECT. The sideband
  replays only the 3 seconds before it attaches and listens until
  `session.closed` (`DurableAssistants::Live.attach`). The same connection
  sends an answer if the call used `ask_agent`.
  After a transient refusal or early closure, it reattaches once to the same
  session without answering again. It keeps captured text, drops
  replayed fragments, and marks the result potentially incomplete.
- **Diagnostics.** The webhook logs the fixed caller decision stage, never
  caller identity header values. The job logs when the sideband opens,
  whether it failed at connect or read, the HTTP status or WebSocket close
  code if the client exposes one, the error class, and transcript
  hand-off. For a refused upgrade it logs the HTTP protocol and a provider
  error code; for HTTP 400 at connect it also logs an error type. Both labels
  come only from fixed lists in a bounded JSON response, or are `unknown`. No
  header values, response bodies or messages, close reasons, or spoken words
  are logged.
  The private encrypted call report can also hold counts keyed by the exact
  generation. Each actual, freshly checked Claude send records the placed
  input count and whether the verified-speaker section was present, absent,
  or unknown. An omitted continuation context is unknown, not absent.
  The existing private reply poll returns only counts already in memory. It
  uses the committed generation's answer identifier and drops optional counts
  rather than looking anything up or exceeding the existing 16 KiB limit.
  Rails counts characters and line feeds in the final speakable string after
  both handoff writes return, not its words or rendered audio. An unanswered,
  withheld, failed, or cancelled handoff leaves none of the four fields in the
  report. After transcript capture and report scheduling, the call report can
  take the successful handoff's counts. The fields have the report's existing
  lifetime and backups and no new reader. A restart, an expired poll, or a
  failed match can leave counts missing. Written turns are excluded.
- **What is kept.** The caller's and agent's transcript fragments are ordered
  by the call timeline and kept as one line per turn. The app marks partial
  captures when the listener lost its connection. The protected record has
  no visitor, agent tool, or download route.
- **The summary.** A caller who matched when the call was accepted must still
  match. The agent must still be in the same workspace and unpaused. The
  app sends the capture once to that agent's configured model, with no tools,
  thread history, fallback or retry. Refusal, a missing capture, an
  unauthorized caller, or an uncertain attempt produces a fixed notice, not
  another request. Appending a final notice does not run the agent.
- **Listening.** A call holds a thread in the `voice` queue while it lasts,
  at most two hours. A call whose accept is `unknown` is not listened to.
  Losing a worker before it checkpoints the capture can lose those words;
  a summary already claimed is never reissued after restart.

Before upgrading, drain voice jobs running old code; the old listener still
posts raw reports. Upgrade the job process and sidecar together before
reopening intake. When rolling back past this protection, keep phone intake
closed unless the owner approves the old behavior. Retain the added table;
do not roll back the migration on a stored transcript. This protects new
captures only; it does not clean old summaries or history.

### Calling out

An agent with a voip.ms number of its own, on the install's voip.ms account,
gains `place_call` (looked up)
once two more settings are set: `VOICE__CALL_TRIGGER_URL`, the gateway's call
trigger on its private address; and `VOICE__CALL_TRIGGER_TOKEN_FILE`, the
path of a read-only file holding its bearer (mounted into the job container,
never an environment variable or credential). A call goes out from that
number, as `line` (`1` and its ten digits), and the call keeps it
(`OutboundCall#from_number`). An agent with no number, a Telnyx one (no
voice trunk yet), or one in a workspace on a voip.ms account of its own (the
gateway dials on the install's account alone) has no `place_call` and makes no call; none falls back to
its workspace's line (`Workspace#phone_line`) or another agent's number. A
client workspace's agents never have it.

A self-serve workspace's agents have it on the same terms, with
three limits:
- A new number counts against `APP__SELF_SERVE_DAILY_NEW_RECIPIENTS`, as a text does.
- Each assistant has `Tool::PlaceCall::MONTHLY_MINUTES` (120) a UTC month. Each call
  is granted what is left, at most `Tool::PlaceCall::CALL_SECONDS` (1,200, the trigger's
  own limit), in seconds, sent to the trigger as `max_seconds` and kept
  on the call (`OutboundCall#max_seconds`); the bridge hangs up at it. A call under
  way holds its whole grant, under the workspace's lock, so calls at once never share
  minutes. Its billed length replaces the grant when its transcript comes, and a call that
  dialled nothing gives it back. With nothing left, a call is refused with
  `Conversation::Failure.monthly_limit` until the 1st.
- It counts toward `APP__SELF_SERVE_MONTHLY_COST_CENTS` at cost
  (`OutboundCall#cost_cents`): `outbound_rates` in `config/voice.yml`, by the dialled
  number's country (`OutboundCall.country`: US or Canada), in 6-second steps
  (`OutboundCall#billed_seconds`). There is no default rate: a call to any other
  country, a US territory or another +1 country included, is refused
  (`Tool::PlaceCall::NoRate`).

The ceiling counts a call's cost once its transcript arrives.

One call at a time goes out through the install's single call slot, whichever
agent's number it is from. While a call is under way
in any workspace (`OutboundCall.under_way`: not ended, and placed within
`OutboundCall::WAIT`, an hour), another is refused before anything is
reserved or rung (`Tool::PlaceCall::LineBusy`), naming nothing of that call.
A call's transcript ends it; one lost without ending holds the slot only
until `WAIT`. The check takes no lock: two calls asked for at the same moment
are left to the gateway's cap on calls at once, which answers 409.

The bearer is read from its file at each call, one trailing newline
stripped, so a rotation needs no restart. A missing, empty or unreadable
file, or one holding anything but one URL-safe token, refuses the call in
its job, before any request. The token is never logged
or named in an error or result.

- **Any number.** There is no list of allowed numbers: the agent may call
  any number it names. A call reaches someone else, so a workspace on the
  normal policy asks first; one that approves everything, its own choice or
  the install's, doesn't.
  The number is checked only as data, in international form (E.164): an
  optional `+`, then 7 to 15 digits, the country code first and never 0.
  Anything else (spaces, letters, punctuation, a leading 0) is refused
  before any request. The trigger must read the number from the body: one
  that dials only its own fixed number ignores the body and rings that
  number instead, so point `VOICE__CALL_TRIGGER_URL` at a trigger path that
  takes a destination.
- **One request, never again.** A call runs in the job role
  (`InvocationCallJob`, queue `calls`), never inside a web request: one
  `POST` to the trigger with the bearer and the number's digits as a JSON
  body (`{"number":"442071838750","line":"16135550100",…}`, the `+` dropped), waiting up to 5 s
  to connect and 45 s for the answer. Its result in the thread is
  `connected` (202: the phone system connected the call, which its own
  answering channel also does; no carrier reports a pickup, so it shows
  neither that anyone came on the line nor two-way sound), `uncertain` (409: busy,
  closed, or it rang and nobody answered; 504, its phone system lost after
  the dial was asked for; any status the trigger doesn't document; or the
  request cut off or timed out after sending: the phone may have rung), or
  `failed` (401, a refused token; 503, its phone system unreachable before
  the dial was asked for; 400, 404, 405 or 413, the trigger's own refusals;
  or no connection: nothing was dialled). A 403 (`Refused: do_not_dial`) is
  a number the gateway never dials: the tool refuses with "That number is on
  the do-not-call list. Don't try it again." (`Tool::PlaceCall::DoNotDial`),
  and the call, not dialled, gives its minutes back. The codes are the trigger's own
  status table; a trigger from before that table gives 503 after a dial too,
  so run one that has it. A 2xx with the header `Transcript: none` means
  the gateway hands the call to the voice agent live; no transcript follows.
  A transcript with none of the other side's words means the call failed, unless
  the bridge sends `voicemail_left: true` (a JSON boolean; anything else is
  422). That is the call's result: the thread is told the agent left its message
  on voicemail and that whether anyone has heard it is unknown
  (`OutboundCall::VOICEMAIL_LEFT`). With the other side's words, it is told as
  any call is.
  None is retried, by its job or the ledger. A job lost mid-call ends, past `Invocation::RUN_LIMIT`, as a call
  that may or may not have happened.
- The trigger's address is private by design, so it is not checked as a
  connector's address is. The tool call is the record of each call; no
  voice-call row is made, as those hold OpenAI's inbound offers.

## Headless delivery

An owner who never opens the app can have every turn's final words reach
her (`Delivery`). Set `delivery` to `headless` on an agent, its workspace or
the workspace's owner, or install-wide with `APP__DELIVERY`; the nearest set
wins (agent, then workspace, then owner, then install), and unset changes
nothing. Headless, a turn with no one to answer (her own alarm or a
routine) sends its final words to the owner by text to her confirmed phone,
else by email (`Conversation::AnswerBack.headless`), titled with its first
sentence, cut at a word to 60 characters, or "A note from" and her name
where that sentence has fewer than three words; never "Re:". It never goes past an
answer back's refusals: a phone that texted STOP gets email instead, and an
agent set to ask before every send sends nothing unasked. A turn she started
by text or email is answered on that channel, as always, and words she typed
in the app are answered in the app.

## Texts through Telnyx

Beside voip.ms, an agent can text from a Telnyx number. Set
`TELNYX__API_KEY` to the key texts are sent with, `TELNYX__PUBLIC_KEY` to the
key Telnyx signs events with (Keys & Credentials, Public Key), and
`TELNYX__POOL` to the install's Telnyx numbers, comma-separated, as
`VOIPMS__POOL`, and `TELNYX__CAMPAIGN_ID` to the install's 10DLC campaign.

Each pool number gets a messaging profile of its own, so a STOP to one number
blocks that number alone, not every number on a shared profile. Run
`bin/rails telnyx:profiles` (a dry run; `CONFIRM=yes` makes them) when a
number joins the pool. For each number without one it makes a profile
(`Telnyx.give_profile`): AI opt-out detection off, so only the filed words
block; its webhook at `https://APP/telnyx/texts`; the stop and start
replies for Canada and the US (`Agent::IncomingText::TELNYX_RULES`), and no
HELP rule, so HELP stays the app's. It moves the number onto that profile and
keeps it on a `TelnyxNumber` row (`registered_at: nil`), so an agent can take
the number immediately without waiting for 10DLC campaign approval. Once
carriers approve `TELNYX__CAMPAIGN_ID`, run `bin/rails telnyx:register`
(`CONFIRM=yes`) to attach each profiled number (`Telnyx.register_on_campaign`)
and stamp `registered_at`: outbound texts and confirmation codes then turn on
automatically with no deploy. Before `registered_at` is stamped, `Agent#text`
refuses every outbound text from that number before any HTTP call, new sign-ups
skip the confirmation-code step on `/setup` and omit `"I've texted you a code"`
from the welcome email, and people can confirm their cell later in Settings.

An agent whose number is in `TELNYX__POOL` sends every text through Telnyx
(`Agent#carrier`); any other number stays on voip.ms. A new self-serve agent
takes an unused Telnyx number before one from `VOIPMS__POOL`; with
`TELNYX__POOL` blank it takes voip.ms's, as before. While the carriers haven't
approved the numbers, `TELNYX__TEXTS_OFF=true` tells each agent on one that it
can't text yet and doesn't offer it `send_text` (`Agent#texts_held?`); blank, or
on voip.ms, nothing changes. Setting `TELNYX__ONLY=true`
stops new self-serve agents from ever falling back to `VOIPMS__POOL`, database
`PhoneNumberOrder` spares, or voip.ms ordering, while existing voip.ms agents
keep working unchanged. Only a Telnyx number with its `TelnyxNumber` row is
given to an agent, at sign-up, at the card, by hand or on a team's Channels
page (`Agent.number_ready?`): one still on the shared profile has no webhook,
so its texts, a STOP among them, would reach no one. A Telnyx number given by
hand gets no voip.ms routing or callback. Ordering still buys only voip.ms
numbers. Telnyx's id for each text is kept, and a send whose answer was lost is
looked up by that id; one Telnyx gave no id for can't be looked up, so a person
says whether it went. Signed `message.finalized` delivery-failure webhooks
(`delivery_failed`, `sending_failed`) mark the matching `Dispatch` `not_sent`
and notify the assistant once (`TelnyxDeliveryReportJob`), and stamp
`code_send_failed_at` on a matching pending `ApprovalPhone`.

Only an event Telnyx's key signed within five minutes is read; anything else
gets 401. That signature stands for voip.ms's read back: a text to an agent's
number answers an approval text (`YES 1234`, `NO`) and confirms a phone by
its code as a voip.ms text does. Telnyx answers the opt-out and opt-in
words itself, blocks or unblocks the sender, and marks the event
(`autoresponse_type` STOP or START): the app sends nothing for them and only
records the stop or start, by that mark alone, never by the words (see **STOP
stops her** below). A HELP, INFO or AIDE word is still answered by the app, as
from voip.ms, and reaches no thread; anything else reaches the agent's thread.
A text from outside `+1`, or with no id, is dropped:
its number is never cut to ten digits.

## Setting it up

1. **A number.** In voip.ms, order a DID in the area you want, and turn on
   SMS/MMS for it in the number's settings.
2. **Texts in.** In the same settings, turn on SMS-to-email and give the agent's
   own address (`docs/email.md`). Each text then reaches its thread as a text
   from the sender's number, told to answer with `send_text`: the app knows
   voip.ms's forwarding by its sender, `sms@voip.ms`, and the number in its
   subject (`AgentsMailbox`). Like any mail it could be forged, and a text
   back still asks the person first, unless the install approves everything.
   Her own people (a member, by a confirmed phone or their number here, or a
   number the workspace routes to her) get her final answer texted back,
   unasked and once, when she answers in words and sends no text, by either
   route below (`Conversation::AnswerBack`), split as `send_text` splits.
   Never a short code, another agent's number, nor an agent set to ask before
   every text. Each counts toward `send_text`'s twenty a day; at twenty, none goes.
   A text arrives in seconds: it lands in a box whose server says the moment
   it does (`docs/email.md`, "How soon it arrives").
   Or set the number's SMS URL callback to the install's (`TextWebhooksController`)
   instead: a text that isn't an answer to an approval text reaches the
   agent's thread from whoever sent it (`Agent::IncomingText`), named when
   it comes from a workspace member's confirmed approval phone
   (`ApprovalPhone`), untrusted either way, and whole, a code or a password
   in it too (`docs/agent.md`, "Nothing in a result is masked"). Only a reply
   with the approval text's code, from that confirmed phone, allows anything.
   A carrier may hand one text over twice under two ids (voip.ms did, a
   second apart): the same words from the same number to the same agent
   within ten seconds (`ReceivedText::COPY_WINDOW`), with no text of hers to
   that number between, are one text, taken once and answered once, on
   voip.ms and Telnyx alike; a retry of one id is one text by its id, as before.
   A cell confirmed by two people in the same workspace names neither: a text
   from it reaches their assistant as from that number, not from either
   person, and its YES approves nothing. Use one route or the other: with
   both, a text arrives twice.
3. **Voicemail.** Make a voicemail box, set the DID's routing to it, and set
   the box to email the agent's address, with a transcript if wanted.
4. **The API.** In voip.ms, Main Menu → SOAP & REST/JSON API: set an API
   password, enable the API, and allow only the install's public address.
   Put the account's email and that
   password in the install's secrets as `VOIPMS__USERNAME` and
   `VOIPMS__PASSWORD`.
5. **The agent.** On the agent's Channels page, under Phone, enter the number.
   The agent learns it in its instructions and gains `send_text`. Clear it to
   take both away.

For new agents in self-serve workspaces, the install can set `VOIPMS__POOL`
to an ordered, comma-separated list of ten-digit North American numbers it
already owns. The first number no agent in the install has is assigned, but
only once the agent's person is ready for one (a mobile given and, with the
sign-up card, the card signed): at the card for a starter, as it is made for
a later agent. A sign-in alone holds none. The pool comes before a spare or
a purchase. Blank
leaves automatic assignment off; an empty or exhausted pool does not stop
agent creation. Other workspaces still assign numbers by hand.

Use only numbers set aside for self-serve, with no previous tenant's SMS or
voicemail forwarding. Assignment only saves the number in the app; it does not
buy numbers, configure forwarding or enable voice. Clearing or deleting an
agent's number makes it available for reuse, so remove a number from the pool
before clearing or deleting it if it should not go to another agent. A number another agent has by
then stays with that agent, and is never offered to anyone else.

## What the app allows

- **From its own number only.** The app sends from the number on the agent;
  the model names only whom to text and what to say. One North American
  number a text.
- **The person first.** Each text asks the person, as an email to outside
  does. Answering "Always" lets the agent text that number unasked from then
  on, or anyone, as the person chooses; Permissions on the agent's page lists
  and removes them. A workspace that approves everything (its own policy,
  or `APP__APPROVALS=everything` as the install's default, docs/permissions.md)
  skips this card, so a text, even one answering a forged text, goes out
  unasked.
- **At most 20 in any 24 hours** (`Tool::SendText::DAILY_LIMIT`). Past that
  the tool refuses, and the person gets one notification. An agent texting
  that much is more likely stuck in a loop than busy.
- **Every text is in the thread,** as the tool call that sent it, with whom
  it went to and what it said.
- A text goes in GSM-7 where it can: curly quotes, dashes, an ellipsis and a
  non-breaking space go as their plain forms (' " - ... and a space,
  `Voipms::PLAIN`), so one of them never pushes a text past one SMS. Live, a
  90-character answer with one curly apostrophe went as two texts, 31 + 58.
- **A text arrives whole as one text**: while it fits one SMS (up to 160
  GSM-7 characters, or 70 with anything outside GSM-7 such as an emoji or
  non-Latin letter; `Voipms.sms?`), it goes via `sendSMS`. Longer texts, up
  to 2,048 characters (`Voipms::TEXT_LIMIT`), go whole as a single MMS on the
  same number via `sendMMS` (`Voipms.send_text`), rather than splitting into
  multiple SMS parts. History: in December 2026 a 187-character MMS never
  arrived; live proof of HA12 is a real MMS over 160 characters reaching a
  phone from a Lanyard agent's number.
- When a single send passes multiple distinct items in an array (such as an
  approval's ask followed by its screen link, or `AnswerBack`'s screen line and
  link), each item goes whole as SMS or MMS in order, five seconds apart
  (`Voipms::PART_GAP`), and an approval's ask to the same agent's people waits
  until an answer back has gone (`AnswerBackJob` and `ApprovalTextJob` share a
  concurrency limit).
- An item's id is looked up via `getSMS` when it fits one SMS or `getMMS` past
  that (`Voipms.sent_id`), and each item voip.ms takes is logged with its
  index and voip.ms's id ("voipms sent part 1/2 id=…"), never its words; a
  later item that fails leaves the send unconfirmed, and nothing goes after it.
  An answer back voip.ms refuses (a JSON status: nothing went) is sent again,
  that item alone, up to three tries; an item it took, or may have, never is.
- **The workspace's rules.** A text from a number the workspace routes to
  another of its agents reaches that agent instead, and a member who named
  one agent as their only contact is texted by no other (`docs/contacts.md`).
- **STOP stops her.** A text that is only an opt-out word, STOP, STOPALL,
  UNSUBSCRIBE, CANCEL, END, QUIT, REVOKE, OPT OUT (or OPTOUT), ARRET or ARRÊT
  (any case, closing punctuation and spaces aside; `Agent::IncomingText::STOPPED`,
  which holds every reply word the FCC counts as revoking consent), stops the
  agent texting that number; the word within a sentence is an ordinary text: no `send_text`,
  answer back, approval text or welcome goes to it. It gets
  one confirmation, in the word's language, and reaches no thread. START or
  UNSTOP from that number, read the same way, turns texts back on, confirmed
  in English then French. On a Telnyx number Telnyx answers these words
  itself, by its messaging profile's rules, and blocks or unblocks the sender;
  the app sends nothing for them and records the stop or start only where
  Telnyx marked the text (`autoresponse_type`), for that one agent (or the
  spare). A word Telnyx didn't mark is an ordinary text there. Its rules must
  include ARRET and the filed texts before an agent texts from a Telnyx number,
  or ARRET gets no answer. HELP, INFO or AIDE, from any number and read the
  same way, gets one text naming the agent and the support address
  (`Agent::IncomingText::HELPED`), each time, even from a stopped number,
  and reaches no thread. EXPORT or EXPORTER from the owner's confirmed cell
  starts her export ([export](export.md)). The numbers are
  kept on the agent (`agents.texts_stopped`). voip.ms keeps no opt-out list
  on a plain number, so there this is the only one. The list belongs to the
  number: when it leaves an agent, or gets a STOP while no agent has it, its row
  in `phone_number_orders` keeps the list, and whichever agent has the number next
  takes it, given or typed in. A number never ordered here gets a row for that
  alone, `released`: it is offered to no one, never ordered, and no part of
  `VOIPMS__ORDER_CAP`. A code the person asks for on the web still goes.

## Cards by text

Card texts are off by default, every kind: a card stays in the app and by
email. Each person chooses in Settings, Notifications, "If none of my devices get notifications":
App only, Then text me or Then email me (`users.when_missed`). Ticking the
texting box for her cell, at sign-up, on /mobile or in Settings, picks Then
text me (`ApprovalPhone#text_cards_on`); texts still need that box ticked
(`ApprovalPhone#textable?`). `agents.texts_approvals` is no longer read.
Either choice sends a card on only where no device of hers gets it
(`Push.reaches?`), or the agent is headless (`Delivery.sends_on?`): with a device, an agent that isn't headless keeps every card in
the app.
An agent with a number texts a card waiting on a person on Then text me with a confirmed phone (`ApprovalPhone`)
from its number, on the install's voip.ms account (`ApprovalText`), as well
as showing it in the app. A deliberate `send_text` is not a card text.

- **A small approval** goes as "Allow Robin to send text? Reply YES 1234 or
  NO.", one SMS. YES needs the code; NO never does. It lasts thirty minutes.
- **A question** (`ask_person`) goes whole, its options numbered: "Robin
  asks: Which day? 1 Monday, 2 Tuesday. Reply with a number, or in words."
  A number picks that option, numbers pick several where several may be
  chosen, and any other words are the answer itself. It has no code, since
  an answer allows nothing, and lasts as long as the question does. Three
  numbers that pick nothing close it by text; it stays open in the app.
- **Whether a message went**, once its provider can't say and a person
  must (`Dispatch`, still unknown or to check before a resend): "Did Robin's
  text to 4165550199 go? Check the phone or voip.ms's message log, then
  reply WENT or DIDN'T." Either says what the card's own buttons say (DIDN'T
  also reads "did not go"). Its texts answer for a day; the card stays on the web.
- A reply answers the newest card texted to that person by that agent; a
  YES with a code, the newest approval; WENT or DIDN'T, the newest message
  asked about. A card answers once: later texts, and any text once it has
  closed, reach the agent's thread.

## When voip.ms is slow to answer

voip.ms has taken 17 to 19 seconds to answer a send, and sent it; once it
took a 172-character MMS and never answered in time, and the call was
recorded failed. So each text is recorded, with a key of its own
(`Dispatch`), before voip.ms is asked, and a send waits 45 seconds for its
answer (15 to connect). An explicit HTTP 5xx fails the send immediately. It
does not start the unknown-send workflow, and the app makes no automatic
retry. Before retrying, check voip.ms's message log and record the result
on the failed text's card. Until someone does, the app refuses an identical
send; if it went, don't resend.

A successful HTTP response with the JSON status exactly `ip_not_enabled`
is an explicit voip.ms refusal, not a send confirmation. A text send
returns that refusal after one request, without retrying or looking up
delivery. For that exact status, other operations, including message
lookups, can still retry on up to two fresh connections. Timeouts,
unreadable or ambiguous replies, and other refusals never trigger this retry.

If the connection breaks after the request starts or the response is
unreadable without an explicit 5xx, the text may already have gone. The app
looks for the same words in the texts (or MMS) the agent's own number sent
that recipient since the send began.

- **Found:** the text was sent, with voip.ms's id, as if it had answered.
- **Not found, or the lookup fails:** the call ends "unknown", with the
  send's key: it may have gone, so the agent is told not to send it again.
  It includes the safe send and lookup reasons, never the provider body or raw exception.
  It counts against the day's 20, as a sent text does. It is never reported
  as failed, which would invite a second send. The app keeps asking voip.ms
  in the background, two minutes on and then less often, up to an hour
  apart, and tells the agent in its thread once it knows:
  - **listed:** it went, with voip.ms's id;
  - **listed nowhere an hour on, or voip.ms can't be asked for a day:**
    still unknown. It is never reported "not sent": voip.ms may list a
    text with other words than those sent, and "not sent" would invite a
    second one. The agent is told not to send it again and to ask its
    person. The text's card in the thread says, in one line, that whether
    it went is still unknown, with **It went** and **It didn't go**. The
    person checks the phone or the number's message log in voip.ms and
    presses one; the card then says who checked and what they said, and
    the agent is told once. After "It didn't go" it may send the same
    words again.
- **Never connected, or refused:** nothing was sent, and the call fails
  saying so.

A text is sent at most once whatever happens:

- A replay of the call reads what was recorded, and one lost mid-send fails
  as lost rather than sending again (`Invocation::RUN_LIMIT`); its recorded
  send is checked as above, and the agent told.
- A call whose send was recorded never sends again, even if its job runs
  twice.
- The agent retrying the same words to the same number is refused, naming
  the first, while that one is still being checked, is still unknown (until
  a person says it didn't go), or went in the last 10 minutes
  (`Dispatch::REPEAT_WITHIN`). The same words after that are a new text.

## A workspace's own voip.ms account

A shared workspace may text through a voip.ms account of its own rather than
the install's, as when its number was ordered on another person's account.
Its owner, on the workspace's page under Texts, names the password manager
entry that holds that account's API username (its email) and API password
(`docs/passwords.md`); the entry must be shared with the workspace's agents,
and must be saved with voip.ms's address (voip.ms or a subdomain of it). The
page shows the owner the entry's name and never its contents; members see only
that the workspace has an account of its own, not the entry's name (as with its
Campfire), and cannot change it. Clearing it ("Use the install's account")
goes back to the install's.

- Each request to voip.ms, whether to send or look up a text or to read or
  change number settings, reads the entry from the vault as the calling agent
  and keeps nothing (`Workspace#voipms_account`). A text lookup uses the same
  account the send went through.
- If the vault can't find the entry, it is saved for another site or no
  address, or it lacks its username or password, the request is refused.
  The install's account is never used instead.
- Where the install has no `VOIPMS__USERNAME`, an agent in a workspace with
  its own account still texts.
- The entry is reserved like a mail account's: no agent can list it, fill it
  in a browser or use it as a key (`Agent#reserved_sign_in?`).
- Texts still come in as before, by that account's SMS-to-email forwarding to
  the agent's address. A number is one agent's across the install, whichever
  account it is on, and must be on its workspace's account: moving an agent to
  a workspace with another account does not move its number. The move page
  says so, in one line beside each such workspace, when the agent has a
  number; the move still goes ahead.

## Checking and changing a number's settings

For a number move, switch on `phone_number_settings` and, if needed,
`change_phone_number_settings` one by one on the agent's Tools page. The
agent looks them up when needed.

- `phone_number_settings()` reads the agent's own number. Pass `number` (ten
  digits) to read another number on the same voip.ms account, or `list: true`
  to list all the numbers on that account. Neither requires the agent to have
  a number of its own. A number voip.ms doesn't return is not on the account.
  The list shows the number, routing, voicemail mailbox and SMS status and
  destinations. A single read also shows the mailbox email and attachment
  settings, and whether SMS callback, webhook and SMPP are enabled. It never
  shows their URLs or credentials, or the mailbox PIN.
- `change_phone_number_settings` changes only the agent's own number, and
  only `sms_forward` (ten digits), `sms_email` (one address) or
  `voicemail_email` (comma-separated addresses, up to 255 characters). Supply
  at least one setting. An empty string turns that SMS forwarding option off
  or clears the mailbox email. A mailbox another number also uses is refused:
  its email is the mailbox's, so changing it would change theirs. The tool
  does not change call routing.
- Every change asks for approval, even in a workspace that approves
  everything. The card shows the old and proposed values. If those values
  change before the write, the card asks again. The result shows the values
  before and after, with a warning if voip.ms doesn't report the requested
  result. To undo, ask to set the `before` values back.
- voip.ms replaces a whole SMS or mailbox record on each write. The app
  carries the other settings forward, refuses an incomplete record, and
  refuses SMS changes while SMPP is enabled (its password can't be read). A
  voicemail-email change needs an assigned mailbox. Nothing is changed if
  either requested replacement fails these checks.

## The account's password

voip.ms has no narrower key: the API password can read every message and
change or cancel the account's numbers. So:

- Only `lib/durable_assistants/voipms.rb` holds it, from the install or its
  workspace's vault entry. The connector allows `sendSMS` and `sendMMS`,
  `getSMS` and `getMMS` to find uncertain sends, `getDIDsInfo` and
  `getVoicemails` to read number settings, and `setSMS` and `setVoicemail` for
  the guarded changes above.
- The API password and mailbox PIN go only in multipart POST bodies sent to
  voip.ms, never in URLs, logs, tool results, approval cards or the sidecar.
- voip.ms takes API calls from the allowed address alone, so the password is
  no use from anywhere else.
- Failure messages use one safe shape for every request. A provider refusal
  shows its HTTP code and the status code VoIP.ms returned, if it is a short
  lowercase code; a code that could echo the API username or password is shown
  only when it is on the fixed list from the open-source VoIP.ms client, and
  anything else is `unrecognised status`. Connection, sending and response
  timeouts are distinguished. No provider body, raw exception, phone number,
  vault entry name or credential is repeated in an error. A text that might
  have gone can be looked up, never sent again automatically. For an uncertain
  settings write, read back before trying again.
