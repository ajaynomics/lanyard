// The sidecar first probes the last visit_website tab with --screen-tab and
// AGENT_SCREEN_ORIGINS, with no credential. --screen-fill takes the returned
// target and the credential in AGENT_SCREEN_SIGN_IN. The target and exact
// HTTPS origin must still match before the credential is typed. Never submits.
// The legacy AGENT_SIGN_IN input is not used by saved screen sign-ins.
import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';

const CDP = process.env.AGENT_CDP ?? 'http://127.0.0.1:9222';
const TAB_FILE = join(homedir(), '.visit-tab');
const SIGN_IN_TAB_FILE = join(homedir(), '.visit-sign-in-tab');
const answer = (reply, code = 0) => { process.stdout.write(`${JSON.stringify(reply)}\n`); process.exit(code); };

const probe = process.argv[2] === '--screen-tab';
const guarded = process.argv[2] === '--screen-fill';
const screen = probe || guarded;
const noted = async file => (await readFile(file, 'utf8').catch(() => '')).trim();
const remembered = () => noted(TAB_FILE);
// visit_website's tab, as its last visit reported it or now on a saved origin
// (a same-tab redirect or a link followed in it). Exact origin, HTTPS only.
const onSavedOrigin = address => { try { const url = new URL(address); return url.protocol === 'https:' && origins.includes(url.origin); } catch { return false; } };
const authorized = async (id, address) => await remembered() === id && (await noted(SIGN_IN_TAB_FILE) === id || onSavedOrigin(address));
const noTab = () => answer({ ok: false, error: 'Open the sign-in page with visit_website first.' });
const changed = () => answer({ ok: false, error: 'The sign-in tab or page changed, so nothing was filled. Open the page with visit_website and ask again.' });
const idPattern = /^[\w-]+$/;
if (screen) setTimeout(() => process.exit(3), 15000).unref();

let signIn, pinned;
if (!probe) {
  try {
    const input = JSON.parse(process.env[guarded ? 'AGENT_SCREEN_SIGN_IN' : 'AGENT_SIGN_IN'] ?? '');
    if (guarded) ({ signIn, target: pinned } = input);
    else signIn = input;
  } catch { answer({ ok: false, error: 'No sign-in was given.' }, 1); }
}
delete process.env.AGENT_SIGN_IN;
delete process.env.AGENT_SCREEN_SIGN_IN;
let origins = [];
if (screen) {
  try {
    origins = probe ? JSON.parse(process.env.AGENT_SCREEN_ORIGINS) : [pinned?.origin];
    if (!Array.isArray(origins) || !origins.length || !origins.every(value =>
      typeof value === 'string' && value.startsWith('https://') && new URL(value).origin === value)) noTab();
  } catch { noTab(); }
}
const site = screen ? pinned?.origin : String(signIn?.host ?? '').toLowerCase().replace(/\.$/, '');
const boxes = signIn?.boxes;
const named = Array.isArray(boxes?.selectors) && boxes.selectors.length > 0 && boxes.selectors.every(each => typeof each === 'string' && each) &&
  typeof boxes.password === 'string' && Boolean(boxes.password);
if (!probe && (!site || !(named || typeof signIn?.password === 'string'))) answer({ ok: false, error: 'No sign-in was given.' }, 1);

// The address's host is the sign-in's, or a name under it (accounts.example.com
// for example.com); never a look-alike or a parent.
function sameSite(url, siteHost) {
  const page = url.hostname.toLowerCase().replace(/\.$/, '');
  return url.protocol === 'https:' && (page === siteHost || page.endsWith(`.${siteHost}`));
}

function sameOrigin(url, allowed) {
  // A sandboxed frame can display the right URL while its origin is opaque.
  return url.protocol === 'https:' && url.origin === allowed && globalThis.origin === allowed;
}
const allowed = screen ? sameOrigin : sameSite;

// One DevTools connection. Frames from another site run in their own process,
// reached as their own target (Target.setAutoAttach, flattened into this
// connection).
async function connect(url) {
  const socket = new WebSocket(url);
  const waiting = new Map(), attached = [];
  const worlds = new Map();
  const worldKey = (session, id) => `${session ?? ''}/${id}`;
  let next = 0;
  const send = (method, params = {}, sessionId, ms = 5000) => new Promise((resolve, reject) => {
    const id = ++next;
    const timer = setTimeout(() => { waiting.delete(id); reject(new Error(`${method} took too long`)); }, ms);
    waiting.set(id, { resolve: value => { clearTimeout(timer); resolve(value); }, reject: error => { clearTimeout(timer); reject(error); } });
    socket.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
  });
  socket.addEventListener('message', event => {
    const message = JSON.parse(event.data);
    if (message.method === 'Target.attachedToTarget' && message.params.targetInfo?.type === 'iframe') {
      attached.push(message.params.sessionId);
      send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true }, message.params.sessionId).catch(() => {});
    }
    if (screen && message.method === 'Runtime.executionContextCreated') {
      const context = message.params.context;
      if (context?.name === 'agent-fill' && context.uniqueId) worlds.set(worldKey(message.sessionId, context.id), context);
    }
    const waiter = waiting.get(message.id);
    if (!waiter) return;
    waiting.delete(message.id);
    message.error ? waiter.reject(new Error(message.error.message)) : waiter.resolve(message.result);
  });
  await new Promise((resolve, reject) => { socket.addEventListener('open', resolve); socket.addEventListener('error', () => reject(new Error('no connection'))); });
  return { send, attached, world: (session, id) => worlds.get(worldKey(session, id)), close: () => socket.close() };
}

// AGENT_TAB is the headless worker's, not a way to choose a screen tab.
const own = !screen && process.env.AGENT_TAB !== undefined;
const id = own ? process.env.AGENT_TAB.trim() : await remembered();
if (guarded && pinned?.tab !== id) changed();
if (screen && !idPattern.test(id)) noTab();
let tab;
try {
  const endpoint = screen ? new URL(CDP) : null;
  if (endpoint && (endpoint.protocol !== 'http:' || endpoint.hostname !== '127.0.0.1' ||
      endpoint.username || endpoint.password || endpoint.search || endpoint.hash)) noTab();
  const base = CDP.replace(/\/$/, '');
  const listed = await fetch(`${base}/json/list`, { signal: AbortSignal.timeout(5000), ...(screen ? { redirect: 'error' } : {}) });
  if (!listed.ok) throw new Error(`status ${listed.status}`);
  tab = (await listed.json()).find(open => open.id === id && open.type === 'page' && open.webSocketDebuggerUrl);
  if (endpoint && tab) {
    const expected = `ws://${endpoint.host}${endpoint.pathname.replace(/\/$/, '')}/devtools/page/${id}`;
    if (tab.webSocketDebuggerUrl !== expected || !['http:', 'https:'].includes(new URL(tab.url).protocol) || !await authorized(id, tab.url)) noTab();
  }
} catch { process.exit(3); }
if (!tab) own ? answer({ ok: false, error: 'Your browser has no tab open.' }) : noTab();
const TAB = own ? 'The tab your browser used last' : 'The tab visit_website last opened';
const hostOf = tab => { try { const url = new URL(tab.url); return url.hostname ? `${url.protocol}//${url.hostname}` : tab.url || 'no page'; } catch { return tab.url || 'no page'; } };

// Runs in one frame, in an isolated world of its own, and asks only this
// frame's own address: a frame on the sign-in's site fills inside another
// site's page (Apple's idmsa.apple.com in www.icloud.com), and a page on the
// site never fills another site's frame. Without `step` it only says what it
// would fill (the username only when the sign-in has one), and whether the
// page asks for an account the sign-in lacks.
//
// A field counts only if a person can see and reach it: not disabled, read
// only, hidden, under aria-hidden or inert, nor smaller than 2 pixels, clipped
// away or off the page's top or left. A select's visually hidden input
// (1 pixel, clipped) has client rects, so having them is not enough.
//
// The username is, with a password field, the field before it marked as one
// (autocomplete, type, or a name, id or label saying user, login or email),
// else the nearest text field before it. Without a password field (a
// username-first step, as Google's and Apple's) only a field marked as one;
// any other text box is not a username.
//
// The account box is, with a password field, a text field before it on its
// form, other than the username's, whose name, id, label, placeholder or
// autocomplete says account, firm, company or organisation, or a customer,
// client or member number (Account Number, User ID and Password, as a bank's).
// A page with one is filled only with the sign-in's account: without it,
// nothing is filled. A field marked for the username is never the account's,
// and a field saying account is the username only when no other text field
// before the password could be.
//
// With a `step` it readies one of those boxes for typing, or finishes it, by
// set(), and says whether the box is ready.
function fill(sameSite, reachable, set, host, withUsername, withAccount, step) {
  if (!sameSite(location, host)) return null;
  const fields = [...document.querySelectorAll('input')].filter(reachable);
  const passwordField = fields.find(field => field.type === 'password');
  const typed = field => ['email', 'text', 'tel'].includes(field.type);
  const labelled = field => [field.name, field.id, field.getAttribute('aria-label'), ...[...(field.labels ?? [])].map(label => label.textContent)].join(' ');
  const marked = field => typed(field) && (field.type === 'email' ||
    String(field.getAttribute('autocomplete') ?? '').toLowerCase().split(/\s+/).some(token => token === 'username' || token === 'email') ||
    /user|login|e-?mail/i.test(labelled(field)));
  // accountNumber, account_no and "Account Number" read alike.
  const words = field => [labelled(field), field.placeholder, field.getAttribute('autocomplete')].join(' ')
    .replace(/([a-z])([A-Z])/g, '$1 $2').replace(/[_\-.]+/g, ' ');
  const accountish = field => typed(field) && !marked(field) &&
    /\b(account|acct|firm|company|organi[sz]ation)\b|\b(customer|client|member)\s*(number|no|num|id|#)/i.test(words(field));
  const before = passwordField ? fields.slice(0, fields.indexOf(passwordField)) : [];
  const usernameField = passwordField ? before.findLast(marked) ?? before.findLast(field => typed(field) && !accountish(field)) ?? before.findLast(typed)
    : fields.find(marked);
  const accountField = passwordField && before.find(field => field !== usernameField && field.form === passwordField.form && accountish(field));
  const url = `${location.origin}${location.pathname}`;
  if (accountField && !withAccount) return { filled: [], accountMissing: true, url };
  const filled = [];
  if (accountField) filled.push('account');
  if (usernameField && withUsername) filled.push('username');
  if (passwordField) filled.push('password');
  const field = { account: accountField, username: usernameField, password: passwordField }[step?.box];
  return { filled, url, ...(withAccount && passwordField && !accountField ? { accountUnused: true } : {}),
    ...(step ? { ready: filled.includes(step.box) && set(field, step.stage) } : {}) };
}

function reachable(field) {
  if (field.disabled || field.readOnly || field.type === 'hidden' || field.closest('[aria-hidden="true"], [inert]')) return false;
  if (field.checkVisibility && !field.checkVisibility({ visibilityProperty: true })) return false;
  const box = field.getBoundingClientRect(), style = getComputedStyle(field);
  if (box.width < 2 || box.height < 2 || box.right + scrollX <= 0 || box.bottom + scrollY <= 0) return false;
  return !/^rect\(0px,? 0px,? 0px,? 0px\)$/.test(style.clip) && style.clipPath !== 'inset(50%)';
}

// A box is typed into as a person types: set() focuses it and selects what it
// holds ('ready'), the browser itself inserts the value (Input.insertText),
// and set() checks the box still has the focus ('typed'). The browser's input
// events are trusted, as a person's are, and some pages enable their button
// only on those. Inserted over the selection, the value replaces what the
// box held. A box is ready only while it has the focus, so the browser types
// into it and nowhere else.
//
// The focus stays on the last box filled, the password: the host's act helper
// reads and types nothing while a password box has it, and its submit sends
// that form. So that box never gets the change event leaving it would send,
// and set() sends one ('last'), as the fill always has. Each earlier box gets
// the browser's own as the focus moves on.
function set(field, stage) {
  if (stage === 'ready') {
    field.focus();
    field.select();
  }
  const focused = document.activeElement === field;
  if (stage === 'last' && focused) field.dispatchEvent(new Event('change', { bubbles: true }));
  return focused;
}

// The boxes the agent named, in one frame on the sign-in's site, as fill()
// is. Each must be a password box a person can see and reach: a text box would
// show the password on the screen, which the model sees. One that is not, or
// is missing, fills none of them. Without `step` it only says so; with one it
// readies or finishes the box at that index, as fill() does.
function fillBoxes(sameSite, reachable, set, host, selectors, step) {
  if (!sameSite(location, host)) return null;
  const found = [];
  for (const selector of selectors) {
    let box = null;
    try { box = document.querySelector(selector); } catch {}
    if (!box) return { missing: selector };
    if (box.tagName !== 'INPUT' || box.type !== 'password' || !reachable(box)) return { notPassword: selector };
    found.push(box);
  }
  return { filled: selectors.map(selector => `password box ${selector}`), url: `${location.origin}${location.pathname}`,
    ...(step ? { ready: Boolean(found[step.box]) && set(found[step.box], step.stage) } : {}) };
}

const ACCOUNT_MISSING = 'Nothing was filled: the page also asks for an account number (or a customer or member number), and the saved sign-in has none. ' +
  'Ask the person for it, and to add it to the sign-in in the password manager as a line "Account: ..." in its description.';
// An "Account:" line with a space in it, or long, is a note someone wrote
// beside the number, not the number: typing it would fill a site's account
// box with a sentence. Nothing is typed, and the agent asks for the line to
// be fixed. The value itself is never repeated.
const ACCOUNT_LONGEST = 40;
const ACCOUNT_ODD = 'Nothing was filled: the saved sign-in\'s "Account:" line does not look like an account number ' +
  `(it has a space in it, or is longer than ${ACCOUNT_LONGEST} characters), so it was not typed into the page's account box. ` +
  'Ask the person to keep only the number on that line in the password manager, with any note on a line of its own.';
const framesOf = tree => [tree.frame, ...(tree.childFrames ?? []).flatMap(framesOf)];
const withUsername = Boolean(signIn?.username);
const withAccount = typeof signIn?.account === 'string' && Boolean(signIn.account);
const evaluate = (world, expression) => page.send('Runtime.evaluate', {
  ...(screen ? { uniqueContextId: world.uniqueId } : { contextId: world.contextId }), returnByValue: true, expression
}, world.sessionId).then(reply => reply?.result?.value ?? null, () => null);
const matching = world => evaluate(world, `((isExact, sites) => sites.find(site => isExact(location, site)) ?? null)(${sameOrigin}, ${JSON.stringify(origins)})`);
const run = (world, step) => evaluate(world,
  `(${fill})(${allowed}, ${reachable}, ${set}, ${JSON.stringify(site)}, ${withUsername}, ${withAccount}, ${JSON.stringify(step ?? null)})`);
const runBoxes = (world, step) => evaluate(world,
  `(${fillBoxes})(${allowed}, ${reachable}, ${set}, ${JSON.stringify(site)}, ${JSON.stringify(boxes.selectors)}, ${JSON.stringify(step ?? null)})`);
const NOTHING = 'The page changed while filling, so nothing was filled.';
const STOPPED = 'The page changed while filling, so filling stopped part way. Look at the page before sending it.';

// Types each box of the plan in turn: the page readies it, the browser types
// the value, and the page checks the focus stayed. The value is never in a
// script. A page that changes the plan or moves the focus stops the fill.
async function typeInto(world, ask, plan, values) {
  let done;
  for (const [index, [box, text]] of [...values].entries()) {
    const ready = await ask(world, { box, stage: 'ready' });
    if (ready?.accountMissing) return { error: ACCOUNT_MISSING };
    if (!ready?.ready || JSON.stringify(ready.filled) !== JSON.stringify(plan)) return { error: index ? STOPPED : NOTHING };
    await page.send('Input.insertText', { text }, world.sessionId);
    done = await ask(world, { box, stage: index === values.size - 1 ? 'last' : 'typed' });
    if (!done?.ready) return { error: STOPPED };
  }
  return done;
}
const NOT_A_BOX = selector => `${selector} is not a password box a person can see, so nothing was filled. ` +
  'Only a password box is filled, so the password never shows on the screen.';

async function fillNamedBoxes(worlds) {
  const found = [];
  for (const world of worlds) {
    const would = await runBoxes(world);
    if (would) found.push({ world, would });
  }
  if (found.length === 0) answer({ ok: false, error: notOnSite() });
  const chosen = found.find(each => each.would.filled);
  if (!chosen) {
    const wrong = found.find(each => each.would.notPassword);
    answer({ ok: false, error: wrong ? NOT_A_BOX(wrong.would.notPassword) : `Nothing on the page matches ${found[0].would.missing}, so nothing was filled.` });
  }
  if (guarded) await beforeFill(chosen.world);
  const done = await typeInto(chosen.world, runBoxes, chosen.would.filled, new Map(boxes.selectors.map((_, index) => [index, boxes.password])));
  signIn = undefined;
  page.close();
  if (done.error) answer({ ok: false, error: done.error });
  answer({ ok: true, filled: done.filled, url: done.url });
}
const notOnSite = () => screen ? 'The sign-in tab has no page or frame on the saved HTTPS origin, so nothing was filled.' :
  `${TAB}, ${JSON.stringify(String(tab.title ?? '').slice(0, 100))}, is on ${hostOf(tab)}, not on ${site} over https, so nothing was filled.`;

const treeIn = sessionId => page.send('Page.getFrameTree', {}, sessionId).then(reply => reply?.frameTree, () => null);
const frameKey = ({ id, loaderId }) => idPattern.test(id ?? '') && idPattern.test(loaderId ?? '') ? `${id}/${loaderId}` : null;

async function frameWorlds() {
  await page.send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true });
  await new Promise(resolve => setTimeout(resolve, 500));
  const worlds = [];
  for (const sessionId of [undefined, ...page.attached]) {
    if (screen && !await page.send('Runtime.enable', {}, sessionId).then(() => true, () => false)) continue;
    const tree = await treeIn(sessionId);
    for (const frame of tree ? framesOf(tree) : []) {
      // A frame in another process is reached through its own target, not here.
      const world = await page.send('Page.createIsolatedWorld', { frameId: frame.id, worldName: 'agent-fill' }, sessionId).catch(() => null);
      if (!world) continue;
      const context = page.world(sessionId, world.executionContextId);
      // Numeric IDs can be reused in another renderer after navigation.
      if (screen && context?.auxData?.frameId !== frame.id) continue;
      worlds.push({ sessionId, contextId: world.executionContextId, uniqueId: context?.uniqueId, frame: frameKey(frame) });
    }
  }
  return worlds;
}

async function isCurrent(root, world) {
  const tree = await treeIn();
  if (!tree || frameKey(tree.frame) !== root) return false;
  let current = true;
  if (world) {
    const frames = world.sessionId ? await treeIn(world.sessionId) : tree;
    if (!frames || !framesOf(frames).some(frame => frameKey(frame) === world.frame)) return false;
    current = await matching(world);
  }
  return await authorized(id, tree.frame.url) && current;
}

async function beforeFill(world) {
  if (await isCurrent(pinned.root, world) !== pinned.origin) changed();
  await page.send('Page.bringToFront');
  if (await isCurrent(pinned.root, world) !== pinned.origin) changed();
}

let page;
try {
  page = await connect(tab.webSocketDebuggerUrl);
  let root;
  if (screen) {
    const tree = await treeIn();
    root = tree && frameKey(tree.frame);
    if (!root) noTab();
    if (guarded && root !== pinned.root) changed();
  }
  let worlds = await frameWorlds();
  if (screen) {
    const matches = new Map();
    for (const world of worlds) {
      if (!world.frame || (guarded && !pinned.frames?.includes(world.frame))) continue;
      const origin = await isCurrent(root, world);
      if (origin) matches.set(origin, [...(matches.get(origin) ?? []), world]);
    }
    const origin = origins.find(each => matches.has(each));
    if (!origin || !await isCurrent(root)) answer({ ok: false, error: notOnSite() });
    worlds = matches.get(origin);
    if (probe) {
      page.close();
      answer({ ok: true, check: 'exact-origin-v1', target: { tab: id, origin, root, frames: worlds.map(world => world.frame) } });
    }
  }
  if (named) await fillNamedBoxes(worlds);
  // First what each frame would fill, with no username or password sent; then
  // the sign-in goes to the one frame chosen: one with a password field
  // first, the page before its frames.
  const found = [];
  for (const world of worlds) {
    const would = await run(world);
    if (would) found.push({ world, would });
  }
  if (found.length === 0) answer({ ok: false, error: notOnSite() });
  const chosen = found.find(each => each.would.accountMissing || each.would.filled.includes('password')) ?? found.find(each => each.would.filled.length);
  if (!chosen) answer({ ok: false, error: 'There is no password field on the page, and no field clearly for the username, so nothing was filled.' });
  if (chosen.would.accountMissing) answer({ ok: false, error: ACCOUNT_MISSING });
  if (chosen.would.filled.includes('account') && (/\s/.test(signIn.account) || signIn.account.length > ACCOUNT_LONGEST)) answer({ ok: false, error: ACCOUNT_ODD });
  if (guarded) await beforeFill(chosen.world);
  const values = { account: withAccount ? signIn.account : '', username: String(signIn.username ?? ''), password: signIn.password };
  const done = await typeInto(chosen.world, run, chosen.would.filled, new Map(chosen.would.filled.map(box => [box, values[box]])));
  signIn = undefined;
  page.close();
  if (done.error) answer({ ok: false, error: done.error });
  answer({ ok: true, filled: done.filled, url: done.url, ...(done.accountUnused ? { accountUnused: true } : {}) });
} catch (error) {
  answer({ ok: false, error: screen ? 'The screen could not verify the saved sign-in tab, so nothing was filled.' : `The page could not be filled (${error.message}).` });
}
