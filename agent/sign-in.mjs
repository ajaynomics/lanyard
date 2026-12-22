// Rails authorizes and spends a saved sign-in once. The password route
// checks the screen before redeeming, then sends the credential only to the
// checked browser user's script. A security answer keeps its own route.
import { readFileSync } from 'node:fs';

const FILL = '/opt/agent/fill.mjs';
const SCREEN_CHECK = 'exact-origin-v1';
const OLD_FILL = Symbol('old fill contract');
export const OLD_SCREEN_HELPERS = "This computer's screen helpers are older than this app: have them updated.";
// In the image since #60; sent with the call to a computer made before it.
const ANSWER_SCRIPT = '/opt/agent/answer.mjs';
const ANSWER = readFileSync(new URL('./guest/answer.mjs', import.meta.url), 'utf8');
const MAX_ANSWER = 64 * 1024;
const textResult = text => ({ output: [{ type: 'text', text }] });
const refused = text => ({ ...textResult(text), isError: true });
const NO_SITE = 'The saved sign-in has no usable HTTPS site in the password manager.';
const NO_SCREEN = 'The screen\'s sign-in tab could not be checked, so nothing was filled. ' +
  'Open the sign-in page with visit_website and ask again. If the screen\'s image is older, ask an operator to update it.';
const NOT_RUNNING = 'The screen\'s browser did not answer. Open the sign-in page with visit_website, then ask again.';
const NOT_FETCHED = 'The saved sign-in could not be fetched, or was already used. Ask to use it again.';
// The screen's own reasons its check may give (guest/fill.mjs, --screen-tab). Only these are
// said: anything else from the screen is said as NO_SCREEN, so no address or other words go on.
const SCREEN_REASONS = ['Open the sign-in page with visit_website first.',
  'The sign-in tab has no page or frame on the saved HTTPS origin, so nothing was filled.',
  'The screen could not verify the saved sign-in tab, so nothing was filled.'];

function httpsOrigin(address) {
  if (typeof address !== 'string') return null;
  const site = address.trim();
  if (!site || /^[/?#]/.test(site) || /[\\\t\r\n]/.test(site)) return null;
  try {
    const url = new URL(/^[a-z][a-z0-9+.-]*:\/\//i.test(site) ? site : `https://${site}`);
    return url.protocol === 'https:' && !url.username && !url.password ? url.origin : null;
  } catch { return null; }
}

export async function hasOldScreenHelpers(env, context) {
  // No origin or secret: a current helper exits before reading the tab or its markers.
  return await run(env, [FILL, '--screen-tab'], {}, context) === OLD_FILL;
}

// fill.mjs holds the password on --screen-fill, so only its own worded reason
// is passed on, as browser.mjs does for visit.mjs; any other line stays out.
const DEVTOOLS_REASON = /^(?:The browser's DevTools did not answer \([^)]*\)|The fill stopped after \d+ seconds: the browser did not answer in time)\.$/;
function notRunning(heard) {
  const said = heard.errors.trim().split('\n').at(-1).trim().match(DEVTOOLS_REASON)?.[0];
  return said ? `${NOT_RUNNING} It said: ${said.length > 200 ? `${said.slice(0, 200)}…` : said}` : null;
}

export async function checkSignInScreen(result, { env }, context) {
  if (typeof env?.onScreen !== 'function') return { error: NO_SCREEN };
  // An older Rails result has no binding to the approved item.
  if (result?.screenCheck !== SCREEN_CHECK) return { error: NOT_FETCHED };
  const origins = Array.isArray(result.sites) ? [...new Set(result.sites.map(httpsOrigin).filter(Boolean))] : [];
  if (!origins.length) return { error: NO_SITE };
  const heard = { errors: '' };
  const checked = await run(env, [FILL, '--screen-tab'], { AGENT_SCREEN_ORIGINS: JSON.stringify(origins) }, context, undefined, heard);
  if (checked === OLD_FILL) return { error: OLD_SCREEN_HELPERS };
  if (!checked) {
    const browserDown = notRunning(heard);
    if (browserDown) return { error: browserDown };
  }
  if (checked?.ok === false) return { error: SCREEN_REASONS.includes(checked.error) ? checked.error : NO_SCREEN };
  const target = checked?.target;
  const frameKey = /^[\w-]+\/[\w-]+$/;
  if (checked?.ok !== true || checked.check !== SCREEN_CHECK || !origins.includes(target?.origin) ||
      typeof target.tab !== 'string' || !/^[\w-]+$/.test(target.tab) || typeof target.root !== 'string' || !frameKey.test(target.root) ||
      !Array.isArray(target.frames) || !target.frames.length || !target.frames.every(key => typeof key === 'string' && frameKey.test(key))) return { error: NO_SCREEN };
  return { target: { origin: target.origin, tab: target.tab, root: target.root, frames: target.frames } };
}

export const screenProof = value => typeof value === 'string' && /^[a-f0-9]{64}$/.test(value);

export async function fillSignIn(signIn, call, result, { env }, context, proof, pinned) {
  if (typeof signIn !== 'function') return refused('Saved sign-ins are not set up here.');
  if (result?.step === 'security_question') return fillQuestion(signIn, call, result, env, context);
  if (proof !== undefined && !screenProof(proof)) return refused(NOT_FETCHED);
  const { target, error } = await checkSignInScreen(result, { env }, context);
  if (error) return refused(error);
  if (pinned && JSON.stringify(target) !== JSON.stringify(pinned)) return refused(NO_SCREEN);

  const extra = proof === undefined ? {} : { screenProof: proof, screenTarget: target };
  let secret;
  try { secret = await redeem(signIn, call, context, { screenCheck: SCREEN_CHECK, ...extra }); } catch (error) {
    console.error(`sign-in: redeem failed (${error?.name ?? 'Error'}${Number.isInteger(error?.status) ? ` HTTP ${error.status}` : ''})`);
    return refused(NOT_FETCHED);
  }
  if (!Array.isArray(secret?.sites) || secret.sites.length !== result.sites.length || secret.sites.some((site, index) => site !== result.sites[index]))
    return refused('The saved sign-in\'s origin changed, so nothing was filled. Ask to use it again.');
  if (typeof secret?.password !== 'string' || !secret.password) return refused('The saved sign-in has no password in the password manager.');

  const named = Array.isArray(result.passwordFields);
  const fill = named ? { boxes: { selectors: result.passwordFields, password: secret.password } } :
    { username: secret.username ?? '', password: secret.password, ...(secret.account ? { account: secret.account } : {}) };
  // An older script that ignores argv reads only AGENT_SIGN_IN, never this key.
  const heard = { errors: '' };
  const reply = await run(env, [FILL, '--screen-fill'], { AGENT_SCREEN_SIGN_IN: JSON.stringify({ target, signIn: fill }) }, context, undefined, heard);
  if (!reply) return refused(notRunning(heard) ?? NOT_RUNNING);
  if (!reply.ok) return refused(String(reply.error ?? 'The page could not be filled.'));
  const name = result.signIn ?? 'the saved sign-in';
  const filled = `Filled the ${listed(reply.filled)} for ${name} on ${reply.url}.`;
  if (named) return textResult(`${filled} Press the page's own button with the desktop tool.`);
  const unused = reply.accountUnused ? ' The page has no box for the saved account number, so it was not needed.' : '';
  return textResult(`${filled}${unused} Press the page's sign-in button with the desktop tool. If the page asks for the password on a next step, ask to use the sign-in again there.`);
}

function redeem(signIn, call, context, extra) {
  return signIn({ actorId: call.actorId, workspaceId: call.workspaceId, conversationId: call.conversationId,
    taskId: call.taskId, callId: call.callId, ...extra }, context.abortSignal);
}

const listed = names => names.length > 1 ? `${names.slice(0, -1).join(', ')} and ${names.at(-1)}` : names.join('');

async function fillQuestion(signIn, call, result, env, context) {
  if (!env?.id?.startsWith('sprites:')) return refused(typeof result.browser === 'string' ?
    'Security questions are not answered in this browser yet: ask the person for the answer.' : 'This agent\'s computer has no screen to sign in on.');
  let secret;
  try { secret = await redeem(signIn, call, context); } catch (error) {
    console.error(`sign-in: security-question redeem failed (${error?.name ?? 'Error'}${Number.isInteger(error?.status) ? ` HTTP ${error.status}` : ''})`);
    return refused(NOT_FETCHED);
  }
  // The saved address's exact HTTPS origin, as a sign-in's fill checks (httpsOrigin): never its host alone.
  const origin = httpsOrigin(secret?.site);
  if (!origin) return refused('The saved sign-in has no site: its web address in the password manager is missing or unreadable.');
  const answers = Array.isArray(secret.answers) ? secret.answers : [];
  const reply = await run(env, [ANSWER_SCRIPT], { AGENT_SIGN_IN: JSON.stringify({ origin, answers }) }, context,
    ['node', '--input-type=module', '-e', ANSWER]);
  if (!reply) return refused('The screen\'s browser is not running; open the page with visit_website, then ask again.');
  if (reply.ok) return textResult(reply.sent ? 'Answered, and sent.' : 'Answered. Press the page\'s button with the desktop tool.');
  if ('question' in reply) {
    const asked = typeof reply.question === 'string' ? reply.question.trim().slice(0, 300) : '';
    return refused(`No stored answer for: ${asked || '(no question was found on the page)'}. Nothing was filled; ask the person for the answer.`);
  }
  return refused(String(reply.error ?? 'The page could not be filled.'));
}

// heard.errors keeps the end of what the script said on stderr, as browser.mjs does.
async function run(env, argv, values, context, legacyQuestionArgv, heard = { errors: '' }) {
  let answer = '';
  const options = { timeout: 45, env: values,
    onOutput: (text, _ctx, info) => {
      if (info?.stream === 'stderr') heard.errors = (heard.errors + text).slice(-4096);
      else if (answer.length < MAX_ANSWER) answer += text;
    } };
  const execute = () => env.onScreen?.(['node', ...argv], options, context);
  if (legacyQuestionArgv) {
    const ran = (await execute()) ?? await env.exec?.(legacyQuestionArgv, options, context);
    try { return ran?.ok ? JSON.parse(answer) : null; } catch (error) {
      console.error(`sign-in: question helper parse failed (${error?.name ?? 'Error'})`);
      return null;
    }
  }
  try {
    const ran = await execute();
    if (!ran?.ok) return null;
    if (ran.value?.exitCode === 0) return JSON.parse(answer);
    if (argv[1] === '--screen-tab' && ran.value?.exitCode === 1) {
      // Before #775 fill.mjs ignored --screen-tab and required AGENT_SIGN_IN.
      const reply = JSON.parse(answer);
      if (reply?.ok === false && reply.error === 'No sign-in was given.' && Object.keys(reply).length === 2) return OLD_FILL;
    }
    return null;
  } catch (error) {
    console.error(`sign-in: screen helper failed (${error?.name ?? 'Error'})`);
    return null;
  }
}
