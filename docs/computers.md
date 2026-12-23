# Computers

An agent's computer is where its file and shell tools run. Rails owns the
choice: the agent's `Computer` row names the kind, and the sidecar receives it
in the agent's definition (`Computer#descriptor`). There is no registry of
providers: a new kind is a new branch in `Computer`, a new module beside
`agent/computers.mjs`, and a row in the table below.

## What a kind must do

| Duty | Sprites | SSH | Local |
| --- | --- | --- | --- |
| Make and remove | Made on first use, one per conversation; stopped, files kept, when its computer is turned off or switched away or its conversation archived (`ComputerStopJob`); deleted with the agent and when its owner is purged (`ComputerRemovalJob`), as is the screen Sprite an SSH computer keeps beside it (`Computer#keeps_screen_sprite?`) | Nothing to make: the folder exists. Deleting the agent leaves the folder as it is | A folder under storage |
| Wake and report its state | Wakes on use; `state` says when a disk comes back from cold storage | Always there, or unreachable | Always there |
| Run commands with live output; read and write files | pi-env's daemon, through the Sprite's relay | pi-env's daemon, over `ssh` | Node, here |
| Keep its disk while asleep | Yes | It is a real disk | Yes |
| git and ssh, to clone, check and push to a repository | Yes: the image carries them | Whatever the machine has | Whatever this machine has |
| Tools to check a document | Yes: the image carries them (below) | Whatever the machine has | Whatever this machine has |
| A desktop and its browser | Yes: the screen, the desktop tool, saved sign-ins, uploads and downloads (`~/browser-files`) | No screen; `visit_website` runs the machine's own Chromium headless, if it has one | No screen |
| Limit its internet | Not by this app: no egress list is set (see below) | None: it is the machine's network | None, or none at all with `AGENT_SHELL_NETWORK=isolated` |
| Command connectors | Through the relay | pi-env's daemon, over `ssh` | Here |
| Isolation | A microVM | None beyond the Unix user | None |

## Checking a document on a Sprite

An agent checks a document itself, on its computer, rather than trusting a
summary of it. The image (`Dockerfile.agent`) carries what that takes:

- **See every page.** `pdftoppm -png` (poppler) draws a PDF's pages, and the
  `read` tool shows each to the model as an image, shrunk to fit 2000x2000.
  Draw them as PNG: the read tool refuses pdftoppm's default PPM, saying so.
  `mutool draw` (MuPDF) draws one poppler refuses.
- **Read the words.** `pdftotext` for a text layer, `tesseract` (English) for
  a scan.
- **Repair or split a PDF.** `qpdf`, and `mutool clean`.
- **Open an archive of any size.** Info-ZIP's `unzip`, which opens ZIP64
  archives (over 4 GB or 65,535 files) that BusyBox's applet cannot, and `7z`
  for anything else.
- **Compare a draft with its source.** GNU `diff`, side by side if asked
  (`diff -y`); LibreOffice Writer renders a `.docx` to PDF first
  (`soffice --headless --convert-to pdf`).
- **Script the rest.** `python3`, `node`.

The image installs each, rather than an operator by hand, because a Sprite
made again from the image keeps only what the image installs.

## A Sprite's size

A Sprite is made with a number of CPUs, an amount of memory and a disk
(`Computer::Size`). Which: the agent's own size, else its workspace's, else
the install's default, part by part. The default is what every Sprite was
made with before sizes were settings: 2 CPUs, 2 GiB of memory and 8 GiB of
disk. Nobody goes past the install's maximum, `PI_DURABLE__COMPUTER_MAX_CPUS`,
`PI_DURABLE__COMPUTER_MAX_MEMORY_MIB` and `PI_DURABLE__COMPUTER_MAX_DISK_MIB`,
each the default when unset, so an install allows bigger Sprites only once it
says so; a size over it is refused, saying the most it allows, and one saved
before the install lowered it is made at the maximum.

- **Who sets it.** The owner of a shared workspace sets its default on its
  members page (Computer size); the owner of the agent's workspace sets the
  agent's own on its Computer page (Size). Everyone else in the workspace
  sees the size in use. A personal workspace has no members page: its owner
  sets each agent's.
- **When it applies.** A Sprite's size is fixed when it is made, and each
  conversation's is made on its first use, so a new size reaches only new
  conversations' computers. One already made keeps its size as it sleeps and
  wakes. To resize it, an operator remakes it with the agent's size
  (`docs/agent.md`, "Holding a computer"), which deletes its files. Nothing
  remakes one by itself.
- **How it travels.** Rails puts it in the computer it sends the sidecar
  (`size: {cpus, memoryMib, diskMib}`) and in the screen's address, which may
  make the Sprite, only when it is not the default; the bridge makes a
  Sprite at it (`wake --size`), else at the default. Only a Sprite has a size.

## An older image

A Sprite keeps the image it was made with until it is remade, which deletes
its home folder (`docs/agent.md`). So a fix in the image's packages reaches
only Sprites made after it; one in its guest files (a New Tab on restart,
say, in Chromium's policy) reaches the others at their next start ("Guest
files", below).

- **What is recorded.** A computer records `PI_DURABLE__COMPUTER_IMAGE`, the
  image new Sprites are made from, when it is made (`Computer#image`).
  `bin/agent` hands the same setting to the sidecar as `SPRITES_IMAGE`, so set
  it on the web, job and agent roles alike. A local computer
  records none; an SSH one records it for the Sprite it keeps for its screen.
  One made before this, or with the setting blank, has none: unknown, so older.
- **What it is a record of.** The agent's computer is a template: each
  conversation's Sprite is made the first time it is used, from the image
  then. The record is the image when the computer was made, so the oldest its
  Sprites can be, not each one's. A computer switched to a Sprite later keeps
  none.
- **What each Sprite runs.** Whenever the sidecar makes or starts a
  conversation's Sprite, it tells Rails (`POST /agent/sprite_images`) the
  image the Sprites platform says it was made from, and the conversation keeps
  it (`Conversation#sprite_image`); a remade one says its new image at its next
  start. The sidecar wakes the Sprite an SSH computer keeps for its screen
  only to bring its guest files ("Guest files"), so that one, and any Sprite
  not started since, is covered by
  `bin/rails computers:images`: a lookup through the sidecar, which wakes
  nothing, for every conversation. Run it after a remake of a kept Sprite. It
  prints how many it recorded, found nothing for, or could not ask, and is
  safe to run again.
- **Keeping one as it is.** A computer an operator marks `keep_image` is
  left on its current image by `Computer::SpriteRefresh`, and its guest files
  are left as its image made them too (below); by name (b1 is agent 1's,
  `Computer.named_after`),
  `bin/rails runner '[1, 2].each { Computer.find_by!(name: Computer.named_after(it)).update!(keep_image: true) }'`
  marks b1 and b2, and `false` clears it.

## Guest files

The scripts and settings the image installs reach a Sprite made before them
at its next start, without a remake (`agent/guest-files.mjs`):

- **What.** Everything `Dockerfile.agent` copies to `/opt/agent/` (the relay,
  `server.js`, the spawner, the screen's scripts, `forge-file.py`,
  `entrypoint.sh`), Chromium's managed policy
  (`/etc/chromium/policies/managed/agent.json`) and openbox's `rc.xml`, from
  the same repository files, owned by root at the image's modes:
  `entrypoint.sh` 0755, the rest 0644. Nothing outside `/opt/agent`,
  `/etc/chromium/policies/managed` and `/etc/xdg/openbox` is ever written, and
  never the platform's ready file.
- **When.** At every sidecar wake of the Sprite, running or not, for a run, a
  command connector, saved files, the screen, or a desktop action or screen
  script on the conversation's own Sprite, before anything uses it. So each
  agent is brought up to date at its own next wake; nothing forces one. A wake
  that finds a desktop action or screen script under way leaves them, and a
  Sprite whose computer is marked `keep_image` is never touched (Rails says so
  in its definition and on the screen's request).
- **Restart.** Only when `server.js`, the relay (`sprite-relay.mjs`) or the
  mask changed (`RESTART_FILES`): one stop and start within the wake, before
  the turn. Any other file is read when next used, with no restart.
  A Sprite kept beside an SSH computer for its screen ("A screen beside
  SSH") is woken first the same way by its screen, desktop tool and screen
  scripts, by name and never made (the bridge's `wake --existing`), but only
  when Rails says its computer's `keep_image` is false, on the retained
  grant and the screen's request. Unsaid (an older Rails), it is left as it is.
- **How.** `/opt/agent/.guest-version` holds a digest of the files. Missing
  or different from the sidecar's, the files go through the platform's
  `files:batch`, eight a call, then the version file alone, then the Sprite
  is stopped and started once so the relay, desktop server and Chromium load
  them. The image writes the same digest at build (`node
  agent/guest-files.mjs --version`, after every guest file), so a Sprite
  made from the current image is not restarted.
- **What it cuts.** A desktop action or screen script asked for while a
  wake refreshes waits for the restart; a wake that finds one under way
  leaves the files to the Sprite's next start. Both hold within one sidecar
  process only.
- **When it fails.** A failed write is one line in the sidecar's log naming
  the Sprite; no version is written and the Sprite starts on its old files.
  So is a refresh skipped for an action under way, or a wake that found the
  Sprite in a state it did not start it from (another start in progress, say).
  Its next start sends the whole set again, which is safe to repeat.
- **Not covered.** A Sprite kept beside an SSH computer that Rails does not
  say `keep_image` for, an operator's remake (made from the image), the
  proof image's extra files, and `/opt/agent/package.json`, which the image
  writes from no file and never changes.

## A Sprite's internet

The app sets no network policy on a Sprite, so it reaches anywhere. Should
one ever be set, end it with a rule that denies everything: a list of allow
rules alone reportedly lets everything through. A test that a site off the
list is refused belongs with it.

## Over SSH

The agent works directly in a folder on a real machine, as one Unix user, as
a person does in a terminal: a home server, a laptop, any machine that answers SSH.
It is a deliberately sharp knife, so it is turned on in three places, all
needed:

1. The install lists it: `PI_DURABLE__COMPUTERS=sprites,ssh`.
2. The person chooses "A machine over SSH" for one agent, and gives the
   machine, the user and the folder. Leave **SSH port** blank for 22, or enter
   an integer from 1 to 65535. The agent's Computer page says where it works
   and that it is not isolated; deleting the agent leaves its folder.
3. The machine lets the agent in: the person adds the agent's own key,
   shown on that page, to the user's `~/.ssh/authorized_keys`, and trusts the
   machine's host key there once, after comparing its fingerprint with one
   they got another way (on the machine, `ssh-keygen -lf
   /etc/ssh/ssh_host_ed25519_key.pub`). A host key that changes is refused,
   never trusted from the page: whoever runs the install removes the old one
   from that agent's `known_hosts` by hand.

A host key is trusted for one host and SSH port. Port 22 keeps the original
`pi-env-<host>` alias, including for existing computers; other ports use
`pi-env-<host>:<port>` in the same keyring. Verify each new endpoint even when
it presents the same fingerprint. The guest screen still forwards only to
its own loopback screen port; that is not the SSH port.

Existing rows need no backfill. Update Rails and the sidecar together before
assigning a non-default port. If rolling back to Rails without this setting,
first turn off any computers using a non-default port: older Rails would
describe them as port 22.

Keys and trust are each agent's own (issue #59). Every agent has its own key
pair and its own list of trusted hosts, so a machine set up for one agent is
closed to every other agent, the same person's included: another agent would
offer a key the machine never saw, against hosts it never trusted. A machine's
user that another person's agent already works as is refused outright, with a
message saying so.

An agent on SSH can do whatever its user can: read that user's files, run
its programs, reach its network. A key of its own does not separate two
agents that work as one user: they share its files. Give each agent a user of its own, with
nothing in its home but the agent's folder, and keep it out of the `docker`
group: on a Docker host that group is root.

pi-env does the SSH (`agent/ssh-computers.mjs`): no prompts, no forwarding,
strict host keys against the person's own `known_hosts` under a fixed alias,
and its small daemon copied to the user's `~/.local/share/pi/tools/`, checked by its
hash before every start. The user must be able to write to `~/.local/share`;
if not, connecting fails with an error naming the folder. A machine used
before pi-env 1.10 keeps an old daemon in `~/.pi/mobile/tools/`: nothing uses
it now, and it can be deleted. Connections are kept per keyring, user, host and port.
Rails names a computer's keyring (`computers.ssh_keyring`, `Computer#ssh_keyring`);
empty means the agent's own, `agent-<agent id>`. Each agent's key pair and
trusted hosts live in `storage/agent/ssh/agents/agent-<agent id>/`, beside the
sidecar's store, so they travel with its backup. A key pair is made on first
use; the private half never leaves the sidecar, and nobody pastes one anywhere.

Before keys were per agent, they were per person: `person-<their id>`, in
`storage/agent/ssh/people/`. Every SSH computer that existed then keeps its
person's keyring in `computers.ssh_keyring`, so nothing on its machine
changes; its person's other agents still share that key and trust. Moving one
to its own key, and removing the shared line from the machine's
`authorized_keys`, is a later, deliberate step. Remaking such a computer gives
it the agent's own key, which then has to be added to the machine and its
host trusted again.

Before keys were per person, the install had one pair, in `storage/agent/ssh/`
itself. If one person used SSH computers then, that pair is still theirs
(`users.ssh_keyring` is `shared`, and their computers then carry `shared`), so
their machines keep working. If several did, nobody keeps it: each person adds
their new key to their machines and trusts them again, and whoever runs the
install removes the old key from those machines.

The sidecar runs in a container on Kamal's `kamal` network. To reach the
machine it runs on, give that network's gateway as the machine (`docker network
inspect kamal -f '{{(index .IPAM.Config 0).Gateway}}'`) and let the host's `sshd` accept that network alone. Docker's default
bridge (172.17.0.1, `host.docker.internal`) is the wrong network for it, and
often firewalled.

`agent/test/ssh-computers.test.mjs` runs pi-env and its daemon for real
against a stand-in `ssh` that plays the host key.

## Install-managed SSH

For a deliberate rollout to selected agents in one personal workspace, add
`configured_ssh` to `PI_DURABLE__COMPUTERS`, preserving the other kinds.
Set the following in trusted install configuration; none has a default.

| Setting (prefix `PI_DURABLE__CONFIGURED_SSH_`) | Value |
| --- | --- |
| `WORKSPACE_ID` | Exact personal workspace record ID. Shared workspaces are never eligible. |
| `AGENT_IDS` | Comma-separated agent record IDs in that workspace. No wildcard. |
| `HOST`, `USER` | SSH hostname (or IPv4 address) and Unix account. |
| `BASE` | Absolute remote directory, no trailing slash; components start with a letter, digit, `_` or `-`, and may also contain `.`. |
| `KEYRING` | Reference `configured-<name>`, never a key or path. The name is 1–48 lowercase letters, digits or hyphens and starts with a letter or digit. |

Nothing switches automatically. An eligible agent uses **Computer → Kind →
Install-managed SSH**, with the computer on. Its existing file and shell
tools run in `<base>/<agent-slug>`, where the slug is the agent's fixed,
install-unique email local part. The directory must already exist; the app
does not create or delete it. If scope or settings cease to match, Rails
sends no computer for that selection, not a fallback. The sidecar rechecks
the current assignment before using a saved SSH definition.

The sidecar expects `id_ed25519` and `known_hosts` in
`<AGENT_STORE parent>/ssh/configured/<keyring>/`. Provision them outside
the app, service-readable only (private key mode `0600`), separate from the
workspace. The independently verified host key in `known_hosts` uses the
alias `pi-env-<host>`. The sidecar does not make a key, enroll a host, or use
ambient SSH config for this kind. An unknown or changed host key stops the
connection; the manual SSH trust page cannot change this keyring.

A directory is a starting point, not a sandbox. These agents share the
configured Unix user's filesystem access and network. Use a dedicated,
unprivileged account with no access to install secrets or other workspaces.

## A screen beside SSH

Both kinds of SSH keep the conversation's existing Sprite for the screen by
default: shell and file tools run on the SSH machine; the browser and desktop
stay on the Sprite (`Computer#retains_browser?`). The install must offer
`sprites`; a held computer or a paused agent has no screen.

The agent's `desktop` and the workspace owner's **Open screen** use the
conversation's existing Sprite name. So do a saved sign-in's fill and a
card's (`list_saved_sign_ins`, `sign_in_with_saved_password`,
`ask_for_sign_in`, `pay_by_card`): the secret goes to that Sprite's
`browser` user, never to the SSH machine. If that name is missing, opening it
fails; the app never creates a Sprite on this path. An independently created
replacement with the same name will be accepted. No guest passes, browser
file transfers or `ask_outside_for_sign_in` are available.
Shell and file tools stay on the SSH machine, and no profile data is copied.

A Sprite stopped while idle is woken by the next screen call, and its relay
answers seconds before its browser does. So a desktop action or a visit on a
Sprite just woken, or restarted for its guest files or relay key, whether by
its own call or by the wake before it, first waits, up to 20 seconds, for the
browser's DevTools to answer, and otherwise fails with "The screen's browser
did not start within 20 s" rather than visit nothing or capture a black
screen. DevTools answers once Chromium itself has: `cdp.mjs` holds its port
from boot, and answers 503 until Chromium has answered on its pipe, and again
after Chromium closes until the one it starts in its place has; the wait
treats that 503 as not up yet. A retained screen's visit whose browser still
does not answer (`visit.mjs` exits 3) tries once more, on the same screen,
after that same wait, and never on a headless browser; if that fails too it
says "The retained screen is unavailable. Its browser did not open the page"
with why in brackets (the exit and the guest's own last line). A check that could
not run at all (no node on the guest, say), or that never answered before its
socket timed out, is never taken for an answer: it fails with "The screen's
browser could not be checked". Only a relay that hangs up without a byte is
taken for an old one. A Sprite whose
relay predates the screen's scripts visits and captures nothing and says
"This computer's image is older than its screen tools, so nothing was done.
Ask an operator to update it." Waiting never helps there, and making the
computer again would lose its browser's sign-ins, so an operator updates its
image instead.

### Use a standard SSH machine's screen

In **Computer** settings, set the guest display (for example `:0`) and the
guest's loopback websockify port (1–65535), then turn on **Use this machine's
screen**. Only standard SSH with this agent's own key can opt in. Turning it
off returns **Open screen** to the retained Sprite if there is one; it does
not turn off the computer or move its files.

Only the workspace owner can open the guest screen. The private Rails relay
uses a separate SSH connection with the existing agent key and pinned host
key. It connects only to the configured loopback screen port, with no
listener or shell. Holding the computer, losing access, or replacing the
target closes the old screen. The relay never looks up or wakes a Sprite for
an opted-in guest.

This is a screen to watch and type on, not a connection to the guest's
browser-user tools. `visit_website` and saved-password fills report
“This machine's browser-user launcher isn't set up.” They do not use another
screen or look up or redeem a saved password. Payment and sign-in cards that
require a screen browser are not offered on this path.

### A browser behind a relay

A standard SSH computer can send its agent's browser to a relay of its own,
at the relay's own address: an SSH account whose forced command hands one
request to a machine's browser-user spawner (`agent/guest/spawner.mjs`). It
is a setting of that one computer, never of the install, and install-managed
SSH computers never take it. There is no field for it on the Computer page;
whoever runs the install sets all three columns from a console:

```shell
bin/rails runner 'Agent.find(<agent id>).computer.update!(ssh_browser_relay_user: "relay", ssh_browser_relay_host: "<relay host>", ssh_browser_relay_port: <port>)'
```

One or two alone are refused, and so is a relay on any computer but standard
SSH with this agent's own key (`agent-<id>`) and without **Use this
machine's screen**. Setting all three to `nil` removes it. A relay set means
the contract `kali-browser/1`, the only one known.

With one set, `visit_website` and a saved sign-in's fill go to the relay, and
no Sprite is kept beside the computer. Rails grants the relay's address
afresh for each call (`Computer#browser_relay`); it is never in the agent's
definition. Each request is one line, `AGENT-COMMAND`, then
`{"command":"node","args":["/opt/agent/<ready|visit|fill>.mjs", ...],"env":{"AGENT_*": ...}}`;
the script's output streams back and ends with the spawner's `agent/exit`
line. Before every visit and fill the sidecar runs `ready.mjs` and stops,
without retrying, unless it exits 0, names `kali-browser/1`, runs as a user
of its own (neither the computer's SSH user nor uid 0), and reports
`devtools.held: true`. A fill also stops before Rails reads the vault unless
the page `visit_website` last opened is https, and before the password is
read unless that page is on the saved sign-in's site. The relay's `fill.mjs`
checks the tab again itself, and never presses a button. `ready.mjs` is the
relay's own script, not part of this app; the client is tested against a live
relay's captured output (`agent/test/fixtures/kali-ready.out`).

The relay has its own key, `relay_ed25519`, in the computer's keyring
(`storage/agent/ssh/agents/agent-<agent id>/`, beside `id_ed25519` and
`known_hosts`). Whoever runs the install places it there, service-readable
only (mode `0600`), and adds the relay's host key to that `known_hosts`, after
checking its fingerprint, under `pi-env-<relay host>:<port>`
(`pi-env-<relay host>` on port 22). Rails never touches the key; the sidecar
only checks that the file is there and hands its path to ssh, and never falls
back to `id_ed25519`: ssh is given only
`relay_ed25519`, with no config file, no agent, no forwarding, no `HOME` and
strict host keys. Without `relay_ed25519` or the trusted relay host, nothing
is run.

## boxd

A boxd machine is an agent's own microVM on boxd, chosen per agent: an
operator sets one agent's computer to "A boxd machine", and every other agent
stays where it is. It is offered only where `PI_DURABLE__COMPUTERS` lists
`boxd`; the sidecar's `BOXD_API_KEY` alone turns nothing on. It runs the
agent's files, shell and browser (`visit_website`, `browser_upload`) through
`agent/boxd-bridge.mjs`, made from the same image as a Sprite. Its owner can
watch its screen, by `screen_link` or the screen page (`Computer#watchable?`),
but no guest pass opens it, and no card or saved sign-in goes to it yet
(`Computer#screen?`). It has no command connectors or nightly image refresh
yet, and goes with its agent, as a Sprite does. A self-serve workspace is
never offered it unless `PI_DURABLE__SELF_SERVE_BOXD=true` (off by default);
production boot refuses to start if `PI_DURABLE__COMPUTERS`,
`PI_DURABLE__SELF_SERVE_BOXD` and `APP__STARTER_COMPUTER` are out of sync.
To switch existing Sprites agents to boxd cleanly before removing `sprites`
from `PI_DURABLE__COMPUTERS`, run
`AGENT_IDS=1,2,3 DRY_RUN=1 bin/rails computers:switch_to_boxd` (then without
`DRY_RUN=1`): it validates every agent upfront, is idempotent, stops the old
Sprites with files kept, and never deletes anything on Sprites or boxd. Every boxd machine sleeps after 15 idle minutes: one made so,
and one already there set so each time it is woken. Its own web address,
`<machine>.<zone>`, needs a boxd sign-in, set once it is ready and on every
wake; if that fails, the turn fails and the machine is kept. A machine made
for a turn that misses its first start's 8 minutes is deleted, never one an
earlier turn made.

Every boxd machine is created in Frankfurt (`fra`, pinned in
`agent/boxd-bridge.mjs` and never left to `BOXD_REGION` or a cluster default)
with `isolated: true` and `ssh: false`. Just before creating a machine, the
bridge calls `boxd.orgs.getProxyAuthDefault()` and refuses to create unless
`enabled === true`; right after `create()` (only for a machine created by that
call, before anything of a customer's is on it), it calls
`boxd.machines.proxies.list(name)` and deletes the newly created machine if the
`isDefault: true` route does not confirm `auth === true` (`proxies.setAuth(name, 'on')`
still runs once ready and on every wake, and an existing machine is never
deleted on refusal). Before starting, resuming, waking, or
using any boxd machine (`wake`, `serve`, `browser`, `screen`, `desk`), the
bridge checks that boxd's response explicitly confirms
`networking.isolated === true`, no attached shared `networks`, `ssh === false`
(disabled), and `fra` (when boxd reports a region). If boxd ignores any of
those settings or does not confirm them, the bridge refuses with a clear error
and never deletes or replaces the machine automatically.

### What an isolated boxd machine can still reach

From boxd's documentation (`docs.boxd.sh/use-cases/sandboxes`,
`guides/vm-to-vm`, `guides/egress`, `guides/proxy-sign-in`,
`guides/env-secrets`, `use-cases/agentic-saas`):

- **Other computers:** An isolated machine never joins the org's default
  private network and can never reach, or be reached by, another isolated
  machine (private IP, `<machine>.boxd` internal DNS, or in-machine
  `boxd machine exec`/`cp`). With no named networks assigned, it has no private
  peers at all. It can reach **non-isolated** machines in the same region only
  if an operator explicitly attaches a shared named network (`setNetworks` /
  `boxd machine networks`), and—because outbound internet stays open—it can
  still reach another machine's public HTTPS address (if proxy sign-in is off)
  or public raw TCP/UDP port forward over the internet.
- **The internet:** Unrestricted outbound internet by default (DNS, HTTP/HTTPS,
  and raw TCP/UDP). `isolated: true` and egress allowlists are independent, and
  `agent/boxd-bridge.mjs` sets no egress allowlist. If an egress allowlist is
  added later, the hosts of any host-bound secret attached to the machine stay
  reachable.
- **Its own public address:** Keeps its public HTTPS address
  (`<machine>.boxd.sh` in Frankfurt) and keeps inbound SSH enabled by default
  unless turned off (`ssh: false` / `machines.setSsh(id, false)`). Isolation is
  not an ingress firewall: `agent/boxd-bridge.mjs` puts the default web route
  behind a boxd sign-in (`proxies.setAuth(name, 'on')`, admitting the owner and
  org members on shared machines) and fails if the route stays public, while any
  extra named proxy or raw port forward follows its own setting.
- **The account:** boxd removes the in-machine `boxd` CLI, the metadata
  endpoint/adapter (so automatic SDK auth and `deleteSelf()` do not work),
  integrations and the `run` CLI, agent logins, and the laptop bridge. However,
  boxd's org and personal **env vars and secrets** whose scope covers the
  machine (`private`, `shared` on shared machines, or `all`) are withheld only
  at boot and **still arrive inside `exec` and SSH sessions** (host-bound
  secrets arrive as `bxds_` placeholders substituted on outbound HTTPS to their
  allowed domains). Keep scoped org/account env vars and secrets empty (or
  `unattached` only) on the boxd organization used for agent computers.

## Named computer pilot (offline)

One agent with a working default can declare one additional Boxd computer.
In the offline fixture, a `read`, `write`, `edit` or `bash` call may give
its exact `computer` name. Omit the name to use the conversation’s usual
computer, just as before. A bad or unavailable name never falls back.
Screens, uploads, command connectors, notes and other tools stay on the
default. Oversized results from an explicit file or shell call stay on
the computer that ran it.

The two pilot definition settings default to blank. Even a definition that
names a computer cannot open it without an admitted sidecar transport bound
to that exact agent, owner and machine. The fixture injects a stub and checks:

- one machine, sized to 1 vCPU and 4 GiB;
- hibernation requested after 900 seconds of network inactivity;
- concurrent requests share one open attempt; an unknown outcome is not retried.

There is no Boxd network client or activation path for a production install
in this slice. Do not set the pilot fields on a deployed app. Hibernation is
not a spending limit. Live admission, custody and all-in limits need their
own review.
