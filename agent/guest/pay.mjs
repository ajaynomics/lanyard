// --checkout-check proves the visit's checkout document is still in front,
// before the sidecar asks for a card. --checkout-fill takes exactly that
// proof again. Only the browser user runs this, and no command submits.
import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { checkoutOrigin, checkoutProof, foregroundCheckout, paymentCheck, paymentTab } from './payment-target.mjs';

const CDP = process.env.AGENT_CDP ?? 'http://127.0.0.1:9222';
const TAB_FILE = join(homedir(), '.visit-tab');
const answer = (reply, code = 0) => { process.stdout.write(`${JSON.stringify(reply)}\n`); process.exit(code); };
const noted = async file => (await readFile(file, 'utf8').catch(() => '')).trim();
const changed = () => answer({ ok: false, error: 'The checkout tab, page, or HTTPS origin could not be verified.' });
const probe = process.argv[2] === '--checkout-check';
let origin, pinned, card;
if (probe) origin = process.env.AGENT_PAYMENT_ORIGIN;
else if (process.argv[2] === '--checkout-fill') {
  try { ({ origin, proof: pinned, card } = JSON.parse(process.env.AGENT_PAYMENT_FILL ?? '')); } catch (error) {
    console.error(`pay: invalid payment payload (${error?.name ?? 'Error'})`);
    changed();
  }
  if (!checkoutProof(pinned) || typeof card?.number !== 'string' || !card.number) changed();
} else changed();
delete process.env.AGENT_PAYMENT_FILL;
if (!origin || checkoutOrigin(origin) !== origin) changed();
setTimeout(() => process.exit(3), (probe ? 15 : 38) * 1000).unref();

const id = await noted(TAB_FILE), proof = await noted(paymentTab);
if (!/^[\w-]+$/.test(id) || !checkoutProof(proof) || (!probe && proof !== pinned)) changed();
const get = async path => {
  const response = await fetch(`${CDP}/json/${path}`, { redirect: 'error', signal: AbortSignal.timeout(5000) });
  if (!response.ok) throw new Error('Browser unavailable');
  return response.json();
};
let tab, browser;
try {
  const endpoint = new URL(CDP);
  if (endpoint.protocol !== 'http:' || endpoint.hostname !== '127.0.0.1' ||
      endpoint.username || endpoint.password || endpoint.search || endpoint.hash) changed();
  const wire = `ws://${endpoint.host}${endpoint.pathname.replace(/\/$/, '')}/devtools`;
  const [pages, version] = await Promise.all([get('list'), get('version')]);
  tab = pages.find(open => open.id === id && open.type === 'page' && open.webSocketDebuggerUrl === `${wire}/page/${id}`);
  browser = version.webSocketDebuggerUrl;
  if (typeof browser !== 'string' || !browser.startsWith(`${wire}/browser`) ||
      !/^(?:\/[\w-]+)?$/.test(browser.slice(`${wire}/browser`.length))) changed();
} catch (error) {
  console.error(`pay: DevTools discovery failed (${error?.name ?? 'Error'})`);
  changed();
}
if (!tab || checkoutOrigin(tab.url) !== origin) changed();

// A payment provider's own frame is allowed under the exact checkout
// origin; a frame inside a different site's frame is not.
function onCheckout(origin, url) {
  if (location.protocol !== 'https:' || globalThis.origin !== location.origin || document.visibilityState !== 'visible') return false;
  const ancestors = location.ancestorOrigins;
  return ancestors?.length ? [...ancestors].every(each => each === origin) : location.href === url && document.hasFocus();
}

// Fields are
// found as browsers' autofill finds them: by autocomplete first, then by name.
// A value is set as a person's typing would be (the native setter, then input
// and change events), so the page's own scripts see it. Returns what it
// filled, or null when this frame is not one to fill. Beside the card (the
// second pass, once the number is in) it fills only the name on the card and
// the billing postal code, where the page marks them so and they are empty: a
// checkout's own form around a payment provider's card frame.
function fill(matches, origin, url, card, beside) {
  if (!matches(origin, url)) return null;
  const visible = field => !field.disabled && !field.readOnly && field.getClientRects().length > 0;
  const fields = [...document.querySelectorAll('input, select')].filter(visible);
  const words = field => [field.name, field.id, field.getAttribute('aria-label'), field.placeholder, field.labels?.[0]?.textContent]
    .filter(Boolean).join(' ').toLowerCase();
  const find = (autocomplete, pattern) => fields.find(field => field.autocomplete === autocomplete) ??
    fields.find(field => !field.autocomplete?.startsWith('cc-') && pattern.test(words(field)));
  const set = (field, value) => {
    const prototype = field instanceof HTMLSelectElement ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
    if (field instanceof HTMLSelectElement) {
      const option = [...field.options].find(each => [each.value, each.text].some(text => text.trim() === value || Number(text) === Number(value)));
      if (!option) return false;
      value = option.value;
    }
    Object.getOwnPropertyDescriptor(prototype, 'value').set.call(field, value);
    field.dispatchEvent(new Event('input', { bubbles: true }));
    field.dispatchEvent(new Event('change', { bubbles: true }));
    if (!(field instanceof HTMLSelectElement) && !beside) field.style.setProperty('-webkit-text-security', 'disc', 'important');
    return true;
  };
  const filled = [];
  if (beside) {
    const name = fields.find(field => field.autocomplete === 'cc-name');
    if (name && !name.value && card.name && set(name, card.name)) filled.push('name');
    const postal = fields.find(field => field.autocomplete === 'billing postal-code');
    if (postal && !postal.value && card.postalCode && set(postal, card.postalCode)) filled.push('postal code');
    return filled;
  }
  const month = String(card.expMonth).padStart(2, '0'), year = String(card.expYear);
  const number = find('cc-number', /card.?num|cc.?num|cardnumber/);
  if (number && set(number, card.number)) filled.push('number');
  const expiry = find('cc-exp', /expir|exp.?date|mm ?\/ ?yy/);
  if (expiry) {
    const long = /yyyy/i.test(expiry.placeholder) || expiry.maxLength >= 9;
    const value = `${month}${expiry.maxLength >= 7 || expiry.maxLength < 0 ? ' / ' : '/'}${long ? year : year.slice(-2)}`;
    if (set(expiry, value)) filled.push('expiry');
  } else {
    const expMonth = find('cc-exp-month', /exp.*month|month/), expYear = find('cc-exp-year', /exp.*year|year/);
    if (expMonth && set(expMonth, month)) filled.push('expiry month');
    if (expYear && (set(expYear, year) || set(expYear, year.slice(-2)))) filled.push('expiry year');
  }
  const cvc = find('cc-csc', /cvc|cvv|csc|security.?code/);
  if (cvc && card.cvc && set(cvc, card.cvc)) filled.push('security code');
  // The name and postal code only beside the card's own fields, and only when empty.
  if (filled.length) {
    const name = find('cc-name', /name.?on.?card|card.?holder|card.?name/);
    if (name && !name.value && card.name && set(name, card.name)) filled.push('name');
    const postal = find('postal-code', /postal|zip/);
    if (postal && !postal.value && card.postalCode && set(postal, card.postalCode)) filled.push('postal code');
  }
  return filled;
}

// One DevTools connection to the tab. Frames from another site run in their
// own process, reached as their own target (Target.setAutoAttach, flattened
// into this connection); every frame is filled in an isolated world of its own.
const socket = new WebSocket(tab.webSocketDebuggerUrl);
const waiting = new Map(), worldsById = new Map(), sessions = [undefined];
const worldKey = (sessionId, contextId) => `${sessionId ?? ''}/${contextId}`;
let next = 0;
const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
  const id = ++next;
  waiting.set(id, { resolve, reject });
  socket.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
});
socket.addEventListener('message', event => {
  const message = JSON.parse(event.data);
  if (message.method === 'Target.attachedToTarget' && message.params.targetInfo?.type === 'iframe') {
    sessions.push(message.params.sessionId);
    send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true }, message.params.sessionId).catch(() => {});
  } else if (message.method === 'Runtime.executionContextCreated') {
    const context = message.params.context;
    worldsById.set(worldKey(message.sessionId, context.id), context);
  }
  const waiter = waiting.get(message.id);
  if (!waiter) return;
  waiting.delete(message.id);
  message.error ? waiter.reject(new Error(message.error.message)) : waiter.resolve(message.result);
});
const framesOf = tree => [tree.frame.id, ...(tree.childFrames ?? []).flatMap(framesOf)];

async function current() {
  const page = await foregroundCheckout(send, browser, tab.id, origin);
  if (page?.proof === proof && await noted(paymentTab) === proof && await noted(TAB_FILE) === id) return page;
}

try {
  await new Promise((resolve, reject) => { socket.addEventListener('open', resolve); socket.addEventListener('error', reject); });
  const page = await current();
  if (!page) changed();
  if (probe) answer({ ok: true, check: paymentCheck, proof });
  await send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true });
  await new Promise(resolve => setTimeout(resolve, 500));
  const worlds = [];
  for (const sessionId of sessions) {
    if (!await send('Runtime.enable', {}, sessionId).then(() => true, () => false)) continue;
    const tree = (await send('Page.getFrameTree', {}, sessionId).catch(() => null))?.frameTree;
    for (const frameId of tree ? framesOf(tree) : []) {
      // Numeric context IDs can be reused after a renderer or frame change.
      const world = await send('Page.createIsolatedWorld', { frameId, worldName: 'agent-pay' }, sessionId).catch(() => null);
      const context = worldsById.get(worldKey(sessionId, world?.executionContextId));
      if (context?.auxData?.frameId === frameId && context.uniqueId) worlds.push({ sessionId, uniqueContextId: context.uniqueId });
    }
  }
  const filled = [];
  const pass = async beside => {
    const where = `${JSON.stringify(origin)}, ${JSON.stringify(page.url)}`;
    const expression = `(${fill})(${onCheckout}, ${where}, ${JSON.stringify(card)}, ${beside})`;
    for (const { sessionId, uniqueContextId } of worlds) {
      const evaluate = expression => send('Runtime.evaluate', { uniqueContextId, returnByValue: true, expression }, sessionId).catch(() => null);
      const eligible = await evaluate(`(${onCheckout})(${where})`);
      if (eligible?.result?.value !== true) continue;
      if (!await current()) changed();
      const reply = await evaluate(expression);
      const value = reply?.result?.value;
      if (Array.isArray(value)) filled.push(...value.filter(each => !filled.includes(each)));
    }
  };
  await pass(false);
  if (filled.includes('number')) await pass(true);
  card = undefined;
  socket.close();
  if (filled.length === 0) answer({ ok: false, error: 'There is no card field on the page, so nothing was filled.' });
  if (!filled.includes('number')) answer({ ok: false, error: `Only the ${filled.join(', ')} could be filled; the card number field wasn't found.` });
  const filledPage = new URL(page.url);
  answer({ ok: true, filled, url: `${filledPage.origin}${filledPage.pathname}` });
} catch (error) {
  console.error(`pay: checkout fill failed (${error?.name ?? 'Error'})`);
  changed();
}
