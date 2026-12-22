// visit_website: a real browser on the agent's computer, returning the page's
// title, its text and a screenshot the model can see. On a Sprite it shows the
// page in a tab of the screen's Chromium, in front, over CDP
// (agent/guest/visit.mjs), so the logins made there apply and the person sees
// the page; where there is no
// screen (a local computer, or the screen's browser not running) headless
// Chromium loads the page instead. It comes with the computer and never
// without one.
import { obj, str } from '@earendil-works/pi-schema';
import { defineExtension, defineTool } from '@earendil-works/pi-durable';
import { createNodePhotonImages } from '@earendil-works/pi-durable/images/node';
import { hasOldScreenHelpers, OLD_SCREEN_HELPERS } from './sign-in.mjs';
import { SHOT_LIMIT, boundedScreenshot } from './guest/screenshot.mjs';
import { formatError } from './error-code.mjs';

const TIMEOUT_SECONDS = 45;
// visit.mjs on the screen: up to 10 s to choose its tab, then 40 for the page.
const SCREEN_SECONDS = 55;
const MAX_TEXT = 6000;
const MAX_DOM_BYTES = 4 * 1024 * 1024;
const BROWSERS = ['chromium', 'chromium-browser', 'google-chrome'];
const VISIT = '/opt/agent/visit.mjs';
const MAX_SCREEN_ANSWER = 16 * 1024 * 1024;
const HEADLESS_WIDTH = 1280;
const HEADLESS_HEIGHT = 800;

let headlessImages;
const imageProcessor = () => (headlessImages ??= createNodePhotonImages({ worker: false }));

// Cap headless Chromium's screenshot to SHOT_LIMIT base64 JPEG (same cap as
// visit.mjs and server.js). Chromium --screenshot writes PNG bytes even to a
// .jpeg path, so PNGs and oversized images are re-encoded through Photon.
async function boundedHeadlessShot(bytes) {
  const raw = Buffer.from(bytes);
  const isPng = raw.length >= 8 && raw[0] === 0x89 && raw[1] === 0x50 && raw[2] === 0x4e && raw[3] === 0x47;
  const rawB64 = raw.toString('base64');
  if (!isPng && rawB64.length <= SHOT_LIMIT) return rawB64;
  const images = await imageProcessor();
  return boundedScreenshot(async ({ scale }) => {
    const maxWidth = Math.max(1, Math.round(HEADLESS_WIDTH * scale));
    const maxHeight = Math.max(1, Math.round(HEADLESS_HEIGHT * scale));
    const prepared = await images.prepare(new Uint8Array(raw), 'image/jpeg', { maxWidth, maxHeight, maxBytes: SHOT_LIMIT });
    return prepared?.mimeType === 'image/jpeg' ? prepared.data : undefined;
  });
}

// A screen that is not there: its browser did not answer (visit.mjs's exit 3),
// the guest has no node (127), or the script could not start. Says why.
export class ScreenUnavailable extends Error {}

// Why, in a few words: how it ended, then the guest's own last line, cut
// short, with any long hex run (DevTools' token, in an address) hidden.
function reasonFor(why, errors, limit = 200) {
  const line = errors.trim().split('\n').at(-1).trim();
  // visit.mjs words its own error as this one is, so only its reason is kept.
  const said = (line.match(/^The browser could not open \S+ \((.*)\)\.?$/)?.[1] ?? line.replace(/\.$/, '')).replace(/[0-9a-f]{32,}/gi, '…');
  const reason = said ? `${why}: ${said}` : why;
  return reason.length > limit ? `${reason.slice(0, limit)}…` : reason;
}

// A site that refuses automated browsers: the page it showed in place of the one asked for
// answered 403, 429 or 503 under a bot check's title. Said so, naming the site, so the agent hands the person the link;
// never a way around it. A page that answered 200 or 404, or gave no status, is the page. The one detector both the
// screen's visit and the headless one ask.
const REFUSING = new Set([403, 429, 503]);
const BOT_CHECK = /^\s*(?:access denied|attention required|just a moment|verify you are human|pardon our interruption)\b/i;
export function blocked(url, { status, title }) {
  if (!REFUSING.has(status) || !BOT_CHECK.test(title ?? '')) return null;
  return `${new URL(url).hostname} blocks automated browsers. Give the person this link to do this step themselves: ${url}`;
}

// The page in the screen's browser; ScreenUnavailable when there is no screen
// to use. Only a screen that is not there falls back to headless Chromium: one that
// failed or ran out of time is an error, never a headless page the screen
// does not show, since the sign-in and card fillers act on the screen's tab.
// It runs as `browser`, the only user that can reach the screen's DevTools
// (env.onScreen, #60); on a Sprite made before that, as the agent. Its error
// says why, from visit.mjs's last line of stderr, which carries no typed value
// (fill.mjs, which does, runs through sign-in.mjs instead).
// `waitForBrowser`: the script runs only once the screen's browser answers (computers.mjs screenScript).
async function onScreen(env, url, context, { waitForBrowser = false } = {}) {
  let answer = '', bytes = 0, errors = '';
  const options = { timeout: SCREEN_SECONDS, ...(waitForBrowser ? { waitForBrowser } : {}),
    onOutput: (text, _ctx, info) => {
      if (info?.stream === 'stderr') errors = (errors + text).slice(-4096);
      else if (bytes <= MAX_SCREEN_ANSWER) { bytes += text.length; answer += text; }
    } };
  const screen = await env.onScreen?.(['node', VISIT, url], options, context);
  const ran = screen ?? await env.exec?.(['node', VISIT, url], options, context);
  if (!ran) throw new ScreenUnavailable('no screen to run it on');
  if (ran.ok ? [3, 127].includes(ran.value.exitCode) : ran.error?.code === 'spawn_error') {
    // The visit's exit alone can't tell a missing browser from an old helper.
    if (screen && await hasOldScreenHelpers(env, context)) throw new Error(OLD_SCREEN_HELPERS);
    const woke = ran.value?.woke === undefined ? '' : `; the Sprite ${ran.value.woke ? 'was just woken' : 'was already running'}`;
    throw new ScreenUnavailable(reasonFor(`${ran.ok ? `exit ${ran.value.exitCode}` : `spawn_error: ${ran.error.message}`}${woke}`, errors));
  }
  // The screen's own reasons (computers.mjs screenScript) are already worded for the agent.
  if (['screen_not_ready', 'screen_too_old', 'key_refused'].includes(ran.error?.code)) throw new Error(ran.error.message);
  if (!ran.ok || ran.value.exitCode !== 0) {
    const why = ran.ok ? `exit ${ran.value.exitCode}` : ran.error?.code === 'timeout' ? `timed out after ${SCREEN_SECONDS} s`
      : ran.error?.code === 'screen_failed' && ran.error.message ? `screen_failed: ${ran.error.message}` : ran.error?.code ?? 'failed';
    throw new Error(`The browser could not open ${url} (${reasonFor(why, errors, ran.error?.code === 'screen_failed' ? 400 : 200)})`);
  }
  const { title, text, screenshot, status } = JSON.parse(answer);
  const refused = blocked(url, { status, title });
  if (refused) throw new Error(refused);
  return { output: [
    { type: 'text', text: `Visited ${url}\nTitle: ${title || '(none)'}\n\n${text || '(no text found on the page)'}` },
    { type: 'image', data: screenshot, mimeType: 'image/jpeg' }
  ] };
}

// The path of a link that approves a card for a person. No agent opens one:
// publicUrl refuses it, and the screen's Chromium blocks it by managed policy
// (guest/chromium-policy.json URLBlocklist), on every hop.
export const APPROVAL_LINKS = '/approval_links';
const APPROVAL_PATH = new RegExp(`^/+${APPROVAL_LINKS.slice(1)}(?:/|$)`, 'i');

// Public web pages only. The computer shares networks with this app's own
// services, so loopback, private and link-local addresses, bare (single
// label) host names and IP literals outside the public ranges are refused. A
// public name that resolves to a private address is not caught here.
export function publicUrl(input) {
  let url;
  try { url = new URL(String(input).trim()); } catch { throw new Error('That is not a web address.'); }
  if (!['http:', 'https:'].includes(url.protocol)) throw new Error('Only http and https addresses can be visited.');
  if (url.username || url.password) throw new Error('Addresses with a user name or password are not visited.');
  const host = url.hostname.toLowerCase().replace(/\.$/, '');
  if (host.startsWith('[')) throw new Error('IP addresses are not visited; use a public name.');
  const ipv4 = host.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (ipv4) {
    const [a, b] = ipv4.slice(1, 3).map(Number);
    const internal = a === 0 || a === 10 || a === 127 || (a === 100 && b >= 64 && b <= 127) || (a === 169 && b === 254) ||
      (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || a >= 224;
    if (internal) throw new Error('Private and local addresses are not visited.');
  } else if (!host.includes('.') || /(^|\.)(localhost|local|internal|lan|home|arpa)$/.test(host)) {
    throw new Error('Private and local addresses are not visited.');
  }
  // A path that won't decode can't be shown not to be an approval link, so it is refused too.
  // The decoded path alone is checked: decoding leaves the path's plain letters and slashes as they are.
  let decodedPath = null;
  try { decodedPath = decodeURIComponent(url.pathname); } catch {}
  if (decodedPath === null || APPROVAL_PATH.test(decodedPath)) {
    throw new Error('Approval links cannot be visited by an agent.');
  }
  return url.href;
}

const ENTITIES = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ', '#39': "'" };
export function pageText(html) {
  const title = (html.match(/<title[^>]*>([\s\S]*?)<\/title>/i)?.[1] ?? '').replace(/\s+/g, ' ').trim();
  const body = html.replace(/<(script|style|noscript|svg|template|head|title)\b[\s\S]*?<\/\1>/gi, ' ')
    .replace(/<\/(p|div|li|h[1-6]|tr|br|section|article|header|footer)>/gi, '\n').replace(/<br\s*\/?>/gi, '\n')
    .replace(/<[^>]+>/g, ' ').replace(/&(#?\w+);/g, (match, name) => ENTITIES[name.toLowerCase()] ?? match)
    .replace(/[ \t\f\v\r]+/g, ' ').replace(/\n\s*/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
  return { title: decode(title), text: body.length > MAX_TEXT ? `${body.slice(0, MAX_TEXT)}…` : body };
}
const decode = text => text.replace(/&(#?\w+);/g, (match, name) => ENTITIES[name.toLowerCase()] ?? match);

export const visitWebsite = defineTool({
  name: 'visit_website',
  description: 'Open a public web page in a real browser on your computer: your screen\'s browser (a tab of its own for each site, brought to the front), where your logins apply, or headless Chromium when there is no screen. Returns the page title, the text on the page and a screenshot you can look at. Use it to look something up on a site or to check how a page looks.',
  parameters: obj({ url: str({ description: 'The full http or https address to open' }) }),
  // Loading a page again is harmless, so a crash mid-visit simply visits again.
  replay: 'safe',
  // Every visit shares one tab, so a round of visits runs one after another.
  executionMode: 'sequential',
  async execute(args, api, context) {
    const url = publicUrl(args.url);
    const env = api.env;
    if (!env) throw new Error('This agent has no computer turned on.');
    if (env.id?.startsWith('sprites:')) {
      const visited = await onScreen(env, url, context).catch(error => { if (error instanceof ScreenUnavailable) return null; throw error; });
      if (visited) return visited;
    }
    const dir = `${env.cwd}/.browser`;
    const made = await env.createDir(`${dir}/profile`, { recursive: true }, context);
    if (!made.ok) throw made.error;
    const shot = `${dir}/screenshot.jpeg`;
    const flags = ['--headless=new', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage', '--hide-scrollbars',
      '--no-first-run', '--no-default-browser-check', '--mute-audio', `--user-data-dir=${dir}/profile`, '--window-size=1280,800',
      '--virtual-time-budget=4000', '--timeout=30000'];
    // The first browser the computer has: Debian names it chromium, Ubuntu
    // chromium-browser, Google's package google-chrome.
    let pictured, chromium;
    for (const program of BROWSERS) {
      chromium = [program, ...flags];
      pictured = await env.exec([...chromium, `--screenshot=${shot}`, url], { timeout: TIMEOUT_SECONDS }, context);
      if (pictured.ok || pictured.error.code !== 'spawn_error') break;
    }
    if (!pictured.ok) throw new Error(`The browser could not start: ${pictured.error.message}`);
    if (pictured.value.exitCode !== 0) throw new Error(`The browser could not open ${url}.`);
    let html = '', bytes = 0;
    const dumped = await env.exec([...chromium, '--dump-dom', url], { timeout: TIMEOUT_SECONDS,
      onOutput: (text, _ctx, info) => { if (info?.stream === 'stderr' || bytes > MAX_DOM_BYTES) return; bytes += text.length; html += text; } }, context);
    const image = await env.readBinaryFile(shot, context);
    if (!image.ok) throw new Error(`The browser opened ${url} but took no screenshot.`);
    const dumpedOk = dumped.ok && dumped.value?.exitCode === 0;
    if (!dumpedOk) {
      const reason = dumped.ok ? `exit ${dumped.value?.exitCode}` : formatError(dumped.error);
      console.error(`sidecar: browser dump-dom failed (${reason})`);
    }
    const { title, text } = dumpedOk ? pageText(html) : { title: '', text: '' };
    // Headless Chromium gives no HTTP status, so only a page under a bot check's title has it read, once, with curl.
    if (BOT_CHECK.test(title)) {
      const refused = blocked(url, { status: await headlessStatus(env, url, context), title });
      if (refused) throw new Error(refused);
    }
    const screenshot = await boundedHeadlessShot(image.value);
    return { output: [
      { type: 'text', text: `Visited ${url}\nTitle: ${title || '(none)'}\n\n${text || (dumpedOk ? '(no text found on the page)' : '(could not read page text)')}` },
      ...(screenshot ? [{ type: 'image', data: screenshot, mimeType: 'image/jpeg' }] : [])
    ] };
  }
});

// The page's HTTP status, after redirects, from one GET: no retry. None when curl is missing, fails or says no number;
// the page is then visited as before, and the log says why.
async function headlessStatus(env, url, context) {
  let said = '';
  const ran = await env.exec(['curl', '--silent', '--output', '/dev/null', '--write-out', '%{http_code}', '--max-time', '15',
    '--location', '--max-redirs', '5', '--proto', '=http,https', '--proto-redir', '=http,https', '--', url],
  { timeout: 20, onOutput: (text, _ctx, info) => { if (info?.stream !== 'stderr' && said.length < 16) said += text; } }, context);
  const status = ran.ok && ran.value?.exitCode === 0 && /^\d{3}$/.test(said.trim()) ? Number(said.trim()) : undefined;
  if (status === undefined) console.error(`sidecar: browser status read failed (${ran.ok ? `exit ${ran.value?.exitCode}, said ${JSON.stringify(said.slice(0, 16))}` : formatError(ran.error)})`);
  return status;
}

export const browserExtension = defineExtension({ name: 'omakase.browser', tools: [visitWebsite] });

// Why a retained screen did nothing, and what the agent does next.
export const RETAINED_UNAVAILABLE = 'The retained screen is unavailable.';
// A second try from the agent finds the same screen: never asked for.
export const CHECK_COMPUTER = "Ask your owner to check this agent's computer.";

// On a retained browser (runtime.mjs), the page opens on the existing Sprite
// its desktop shows, where a fill finds it; never headless, never elsewhere.
export const retainedVisit = screenFor => defineTool({
  ...visitWebsite,
  async execute(args, api, context) {
    const url = publicUrl(args.url);
    const screen = await screenFor(api, context);
    if (!screen) throw new Error(`${RETAINED_UNAVAILABLE} Its computer could not be reached. Ask your owner to check this agent's computer in its settings.`);
    try {
      return await onScreen(screen, url, context);
    } catch (error) {
      if (!(error instanceof ScreenUnavailable)) throw error;
    }
    // Its browser may still be starting (its Sprite restarted for its guest files)
    // or starting again (cdp.mjs restarts a Chromium that closed): once more, on
    // the same screen, after its bridge waits for DevTools to answer. A browser
    // that does not answer in time is said by that wait; never a third try.
    try {
      return await onScreen(screen, url, context, { waitForBrowser: true });
    } catch (error) {
      if (!(error instanceof ScreenUnavailable)) throw error;
      throw new Error(`${RETAINED_UNAVAILABLE} Its browser did not open the page (${error.message}). ${CHECK_COMPUTER}`);
    }
  }
});
