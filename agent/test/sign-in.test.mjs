// Saved sign-ins: agent/sign-in.mjs (the sidecar's half) with a stand-in
// Sprite, and agent/guest/answer.mjs against a fake Chromium DevTools endpoint
// (fill.mjs is tested against real pages in fill.test.mjs).
// The password reaches the fill command's environment and the page, and
// nothing the model reads.
import assert from 'node:assert/strict';
import test from 'node:test';
import { createServer } from 'node:http';
import { execFile } from 'node:child_process';
import { mkdir, writeFile } from 'node:fs/promises';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { WebSocketServer } from 'ws';
import { fillSignIn } from '../sign-in.mjs';
import { privateDir } from './processes.mjs';

const ANSWER_SCRIPT = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest', 'answer.mjs');
const QUESTION = 'What was the name of your first school?';
const ANSWER = 'lighthouse-meadow-4410';
const OTHER = 'harbour-willow-9182';
const PASSWORD = 'example-test-pass';
const CALL = { actorId: '1', workspaceId: '2', conversationId: '3', taskId: 7, callId: 'toolu_1', tool: 'sign_in_with_saved_password', arguments: { name: 'Bank' } };
const text = result => result.output.map(part => part.text).join('');

function sprite(answer) {
  const runs = [];
  return { runs, api: { env: { id: 'sprites:as-test-b1-c3', async exec(argv, options) {
    runs.push({ argv, env: options.env });
    options.onOutput(JSON.stringify(answer), {}, { stream: 'stdout' });
    return { ok: true, value: { exitCode: 0 } };
  } } } };
}

const SITE = 'https://bank.example/login';
const CHECK = 'exact-origin-v1';
const STEP = { signIn: 'Bank', sites: [SITE], step: 'sign_in', screenCheck: CHECK };
const secret = (more = {}) => ({ sites: [SITE], host: 'bank.example', username: 'maya', password: PASSWORD, ...more });

function screen(answer, probe) {
  const { api, runs } = sprite(answer);
  api.env.onScreen = async (argv, options) => {
    if (argv[2] !== '--screen-tab') return api.env.exec(argv, options);
    runs.push({ argv, env: options.env });
    const [origin] = JSON.parse(options.env.AGENT_SCREEN_ORIGINS);
    options.onOutput(JSON.stringify(probe ?? { ok: true, check: CHECK, target: { origin, tab: 'visit',
      root: 'top/main', frames: ['top/main'] } }), {}, { stream: 'stdout' });
    return { ok: true, value: { exitCode: 0 } };
  };
  return { api, runs };
}
const sent = (runs) => JSON.parse(runs[1].env.AGENT_SCREEN_SIGN_IN).signIn;

test('the password goes to the checked screen command environment, never its arguments or the model result', async () => {
  const { runs, api } = screen({ ok: true, filled: ['username', 'password'], url: SITE });
  const asked = [];
  const signIn = async data => { asked.push(data); return secret(); };
  const result = await fillSignIn(signIn, CALL, STEP, api, {});

  assert.deepEqual(asked, [{ actorId: '1', workspaceId: '2', conversationId: '3', taskId: 7, callId: 'toolu_1', screenCheck: CHECK }]);
  assert.deepEqual(runs.map(run => run.argv), [['node', '/opt/agent/fill.mjs', '--screen-tab'], ['node', '/opt/agent/fill.mjs', '--screen-fill']]);
  assert.deepEqual(runs[0].env, { AGENT_SCREEN_ORIGINS: '["https://bank.example"]' });
  assert.deepEqual(Object.keys(runs[1].env), ['AGENT_SCREEN_SIGN_IN']);
  assert.deepEqual(sent(runs), { username: 'maya', password: PASSWORD });
  assert.equal(result.isError, undefined);
  assert.match(text(result), /^Filled the username and password for Bank on https:\/\/bank\.example\/login\./);
  assert.equal(JSON.stringify(result).includes(PASSWORD), false);
});

test('a pinned saved-password fill sends a fresh target and its private invocation proof to Rails', async () => {
  const { runs, api } = screen({ ok: true, filled: ['username', 'password'], url: SITE });
  const proof = 'a'.repeat(64);
  const expected = { origin: 'https://bank.example', tab: 'visit', root: 'top/main', frames: ['top/main'] };
  const result = await fillSignIn(async data => {
    assert.equal(data.screenProof, proof);
    assert.deepEqual(data.screenTarget, expected);
    return secret();
  }, CALL, STEP, api, {}, proof);
  assert.equal(result.isError, undefined);
  assert.equal(JSON.stringify(result).includes(proof), false);
  assert.deepEqual(JSON.parse(runs[1].env.AGENT_SCREEN_SIGN_IN).target, expected);
});

test('an account goes with the password, but the model reads only the filled fields', async () => {
  const account = '12345';
  const both = screen({ ok: true, filled: ['account', 'username', 'password'], url: SITE });
  const filled = await fillSignIn(async () => secret({ account }), CALL, STEP, both.api, {});
  assert.deepEqual(sent(both.runs), { username: 'maya', password: PASSWORD, account });
  assert.match(text(filled), /^Filled the account, username and password for Bank on https:\/\/bank\.example\/login\./);

  const unneeded = screen({ ok: true, filled: ['username', 'password'], url: SITE, accountUnused: true });
  const plain = await fillSignIn(async () => secret({ account }), CALL, STEP, unneeded.api, {});
  assert.equal(plain.isError, undefined);
  assert.match(text(plain), /The page has no box for the saved account number, so it was not needed\./);

  const missing = screen({ ok: false, error: 'Nothing was filled: the page also asks for an account number, and the saved sign-in has none.' });
  const refused = await fillSignIn(async () => secret(), CALL, STEP, missing.api, {});
  assert.equal(refused.isError, true);
  assert.match(text(refused), /asks for an account number/);
  assert.equal('account' in sent(missing.runs), false);

  for (const result of [filled, plain, refused]) assert.doesNotMatch(JSON.stringify(result), new RegExp(`${account}|${PASSWORD}`));
  assert.doesNotMatch(JSON.stringify(both.runs.map(run => run.argv)), new RegExp(account));
});

test('an image without the exact-origin probe receives no password', async () => {
  const old = screen({}, { ok: true, tab: 'visit' });
  const result = await fillSignIn(() => assert.fail('do not redeem on an old image'), CALL, STEP, old.api, {});
  assert.equal(result.isError, true);
  assert.match(text(result), /image is older/);
  assert.equal(old.runs.length, 1);
});

test('named password boxes use the same origin gate and receive only the password', async () => {
  const boxes = ['#new_password', '#confirm_password'];
  const step = { ...STEP, passwordFields: boxes };
  const { runs, api } = screen({ ok: true, filled: boxes.map(box => `password box ${box}`), url: SITE });
  const result = await fillSignIn(async () => secret({ account: '12345' }), CALL, step, api, {});
  assert.deepEqual(runs[0].argv, ['node', '/opt/agent/fill.mjs', '--screen-tab']);
  assert.deepEqual(sent(runs), { boxes: { selectors: boxes, password: PASSWORD } });
  assert.equal(result.isError, undefined);
  assert.equal(text(result), 'Filled the password box #new_password and password box #confirm_password for Bank on https://bank.example/login. ' +
    'Press the page\'s own button with the desktop tool.');
  assert.equal(JSON.stringify(result).includes(PASSWORD), false);
});

test('a used or refused sign-in and a missing site or password are safe errors', async () => {
  const used = await fillSignIn(async () => { throw new Error(`rails_callback_failed ${PASSWORD}`); }, CALL, STEP, screen({}).api, {});
  assert.equal(used.isError, true);
  assert.match(text(used), /already used/);
  const noSite = await fillSignIn(() => assert.fail('do not redeem a missing origin'), CALL, { ...STEP, sites: [] }, screen({}).api, {});
  assert.equal(noSite.isError, true);
  assert.match(text(noSite), /no usable HTTPS site/);
  const noPassword = await fillSignIn(async () => secret({ password: '' }), CALL, STEP, screen({}).api, {});
  assert.equal(noPassword.isError, true);
  assert.match(text(noPassword), /no password/);
  for (const result of [used, noSite, noPassword]) assert.equal(JSON.stringify(result).includes(PASSWORD), false);
});

test('without a screen neither an ordinary password nor a security answer goes to a headless browser', async () => {
  const signIn = () => assert.fail('do not redeem a headless sign-in');
  for (const more of [{}, { passwordFields: ['#new_password'] }]) {
    const result = await fillSignIn(signIn, CALL, { ...STEP, browser: 'avery', ...more }, {}, {});
    assert.equal(result.isError, true);
    assert.match(text(result), /screen.*could not be checked/);
  }
  const question = await fillSignIn(signIn, CALL, { ...STEP, browser: 'avery', step: 'security_question' }, {}, {});
  assert.match(text(question), /not answered in this browser/);
});

// A fake browser with the agent's tab on `url`. The page's own answer to the
// fill script is `filled`, or what `filled(expression, count)` gives; every
// expression it was sent is kept.
async function fakeChromium(t, url, filled) {
  const expressions = [];
  let port;
  const tab = { id: 'agent-1', type: 'page', url, get webSocketDebuggerUrl() { return `ws://127.0.0.1:${port}/devtools/page/agent-1`; } };
  const server = createServer((request, response) => {
    if (request.url === '/json/list') return response.end(JSON.stringify([tab]));
    response.writeHead(404).end();
  });
  const sockets = new WebSocketServer({ server });
  sockets.on('connection', socket => socket.on('message', raw => {
    const { id, params } = JSON.parse(raw);
    expressions.push(params.expression);
    const value = typeof filled === 'function' ? filled(params.expression, expressions.length) : filled;
    socket.send(JSON.stringify({ id, result: { result: { value } } }));
  }));
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  port = server.address().port;
  t.after(() => new Promise(resolve => { sockets.close(); server.close(resolve); server.closeAllConnections?.(); }));
  return { expressions, url: `http://127.0.0.1:${port}` };
}

// The security question's step: the sidecar sends answer.mjs with the call,
// the answers only in its environment, and the model reads the outcome alone.
test('a security question is answered by a command whose environment alone has the answers', async () => {
  const answers = [{ question: QUESTION, answer: ANSWER }];
  const step = { signIn: 'Bank', step: 'security_question' };
  const { runs, api } = sprite({ ok: true, url: 'https://bank.example/verify', sent: true });
  const result = await fillSignIn(async () => ({ site: SITE, answers }), CALL, step, api, {});

  assert.equal(text(result), 'Answered, and sent.');
  assert.deepEqual(runs[0].argv.slice(0, 3), ['node', '--input-type=module', '-e']);
  assert.match(runs[0].argv[3], /function read\(sameSite, origin\)/, 'the script travels with the call');
  // Only the saved address's exact HTTPS origin goes with the answers: never a host, which a subdomain or another port would match.
  assert.deepEqual(JSON.parse(runs[0].env.AGENT_SIGN_IN), { origin: 'https://bank.example', answers });
  assert.equal(JSON.stringify(runs[0].argv).includes(ANSWER), false);

  const unknown = await fillSignIn(async () => ({ site: SITE, answers }), CALL, step, sprite({ ok: false, question: 'Your favourite colour?' }).api, {});
  assert.equal(unknown.isError, true);
  assert.match(text(unknown), /^No stored answer for: Your favourite colour\?\. Nothing was filled; ask the person/);

  const noField = await fillSignIn(async () => ({ site: SITE, answers }), CALL, step, sprite({ ok: false, error: 'No answer field was found on the page, so nothing was filled.' }).api, {});
  assert.match(text(noField), /No answer field/);
  for (const each of [result, unknown, noField]) assert.equal(JSON.stringify(each).includes(ANSWER), false);

  // A saved address with no HTTPS origin answers nothing, and nothing runs.
  for (const site of ['http://bank.example/login', 'https://reader@bank.example/login', '', undefined]) {
    const none = sprite({ ok: true, url: 'https://bank.example/verify', sent: true });
    const unsure = await fillSignIn(async () => ({ site, answers }), CALL, step, none.api, {});
    assert.equal(unsure.isError, true, String(site));
    assert.match(text(unsure), /^The saved sign-in has no site/, String(site));
    assert.deepEqual(none.runs, [], `${site}: nothing runs`);
  }
});

const answerOn = (home, cdp, signIn) => new Promise(resolve => {
  execFile(process.execPath, [ANSWER_SCRIPT], { env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: cdp, AGENT_SIGN_IN: JSON.stringify(signIn) } },
    (error, stdout, stderr) => resolve({ code: error?.code ?? 0, reply: stdout ? JSON.parse(stdout) : null, stdout, stderr }));
});
const SAVED = { origin: 'https://bank.example', answers: [{ question: 'Your first pet?', answer: OTHER }, { question: QUESTION, answer: ANSWER }] };
// The page reads as `shown`, then answers the fill with `{sent: true}`.
const pageShowing = shown => (_expression, count) => (count === 1 ? {
  url: 'https://bank.example/verify',
  fields: shown.names.map(() => ({ id: '', name: '', type: 'text', form: { id: '', name: '', method: '', action: '' } })),
  ...shown
} : { sent: true });

test('answer.mjs fills only the saved answer whose question is the page\'s, the same but for case and spacing', async t => {
  const home = await privateDir('omakase-answer-');
  await writeFile(join(home, '.visit-tab'), 'agent-1');
  for (const asked of [QUESTION, '  what was the name of your first school? ', 'WHAT  WAS THE NAME\nOF YOUR   FIRST SCHOOL?']) {
    const chromium = await fakeChromium(t, 'https://bank.example/verify?x=1', pageShowing({ names: [['Username'], [asked]], texts: [] }));
    const result = await answerOn(home, chromium.url, SAVED);
    assert.deepEqual(result.reply, { ok: true, url: 'https://bank.example/verify', sent: true }, asked);
    assert.equal(chromium.expressions.length, 2);
    assert.equal(chromium.expressions[0].includes(ANSWER) || chromium.expressions[0].includes(OTHER), false, 'reading the page sends no answer');
    assert.ok(chromium.expressions[1].includes(`, 1, "${QUESTION}", `), 'the named field and exact saved question');
    assert.ok(chromium.expressions[1].endsWith(`, "${ANSWER}")`), 'only its answer');
    assert.equal(chromium.expressions[1].includes(OTHER), false, 'no other answer reaches the page');
    assert.equal(result.stdout.includes(ANSWER), false);
  }

  const inText = await fakeChromium(t, 'https://bank.example/verify', pageShowing({ names: [[]], texts: ['Security check', `${QUESTION}`] }));
  assert.equal((await answerOn(home, inText.url, SAVED)).reply.ok, true, 'a question in the page\'s text, with one field to answer in');
  assert.ok(inText.expressions[1].includes(`, 0, "${QUESTION}", `));
  assert.ok(inText.expressions[1].endsWith(`, "${ANSWER}")`));
});

test('answer.mjs fills nothing when no saved question is the page\'s, when the field is unclear, or on another site', async t => {
  const home = await privateDir('omakase-answer-');
  await writeFile(join(home, '.visit-tab'), 'agent-1');

  for (const asked of ['What was the name of your first school', 'What was the name of your first school, exactly?']) {
    const unknown = await fakeChromium(t, 'https://bank.example/verify', pageShowing({ names: [[asked]], texts: [] }));
    assert.deepEqual((await answerOn(home, unknown.url, SAVED)).reply, { ok: false, question: asked }, 'punctuation counts');
    assert.equal(unknown.expressions.length, 1, 'nothing was filled');
  }

  for (const names of [[[], []], [[QUESTION], [QUESTION]], [['Your first pet?'], [QUESTION]]]) {
    const twoFields = await fakeChromium(t, 'https://bank.example/verify', pageShowing({ names, texts: [QUESTION] }));
    assert.match((await answerOn(home, twoFields.url, SAVED)).reply.error, /No answer field/);
    assert.equal(twoFields.expressions.length, 1, 'an ambiguous page receives no answer');
  }

  const noAnswers = await fakeChromium(t, 'https://bank.example/verify', pageShowing({ names: [[QUESTION]], texts: [] }));
  assert.deepEqual((await answerOn(home, noAnswers.url, { origin: 'https://bank.example', answers: [] })).reply, { ok: false, question: QUESTION });

  for (const url of ['https://bank.example.evil.test/verify', 'http://bank.example/verify', 'https://evilbank.example/']) {
    const elsewhere = await fakeChromium(t, url, pageShowing({ names: [[QUESTION]], texts: [] }));
    const result = await answerOn(home, elsewhere.url, SAVED);
    assert.match(result.reply.error, /not on https:\/\/bank\.example, so nothing was filled/, url);
    assert.deepEqual(elsewhere.expressions, [], `${url}: nothing was sent to the page`);
  }
});

// The tool's contract is the exact HTTPS origin, as a sign-in's: a subdomain, another port or http is
// another site.
test('answer.mjs answers only on the saved sign-in\'s exact HTTPS origin: never a subdomain, another port or http', async t => {
  const home = await privateDir('omakase-answer-');
  await writeFile(join(home, '.visit-tab'), 'agent-1');
  const saved = { ...SAVED, origin: 'https://bank.example' };
  for (const url of ['https://login.bank.example/verify', 'https://bank.example:8443/verify', 'http://bank.example/verify']) {
    const elsewhere = await fakeChromium(t, url, pageShowing({ names: [[QUESTION]], texts: [] }));
    const result = await answerOn(home, elsewhere.url, saved);
    assert.equal(result.reply?.ok, false, url);
    assert.match(result.reply.error, /, not on https:\/\/bank\.example, so nothing was filled\.$/, url);
    assert.deepEqual(elsewhere.expressions, [], `${url}: nothing was sent to the page`);
  }

  const exact = await fakeChromium(t, 'https://bank.example/verify', pageShowing({ names: [[QUESTION]], texts: [] }));
  assert.deepEqual((await answerOn(home, exact.url, saved)).reply, { ok: true, url: 'https://bank.example/verify', sent: true });

  // In the page as well: a document that moved to a subdomain or another port reads and fills nothing.
  const { runInNewContext } = await import('node:vm');
  for (const moved of ['login.bank.example', 'bank.example:8443']) {
    const page = answerPage(moved);
    assert.equal(runInNewContext(exact.expressions[0], page.context), null, moved);
    assert.equal(runInNewContext(exact.expressions[1], page.context), null, moved);
    assert.equal(page.fields.some(each => each.typed), false, moved);
  }
});

function answerPage(hostname = 'bank.example') {
  class HTMLInputElement {
    constructor(type, label, shown = true) {
      Object.assign(this, { type, shown, events: [], disabled: false, readOnly: false, placeholder: '', labels: label ? [{ innerText: label }] : [] });
      this.form = { requestSubmit: () => { this.sent = true; } };
    }
    getAttribute() { return null; }
    getClientRects() { return this.shown ? [{}] : []; }
    dispatchEvent(event) { this.events.push(event.type); }
  }
  Object.defineProperty(HTMLInputElement.prototype, 'value', { set(value) { this.typed = value; } });
  const fields = [new HTMLInputElement('hidden', 'Token'), new HTMLInputElement('text', 'Hidden one', false), new HTMLInputElement('text', QUESTION)];
  const context = { location: new URL(`https://${hostname}/verify`), HTMLInputElement, Event: class { constructor(type) { this.type = type; } },
    document: { querySelectorAll: () => fields, body: { querySelectorAll: () => [] }, getElementById: () => null } };
  return { fields, context };
}

test('in the page, the question is read from labels, and the answer is typed hidden and its form sent', async t => {
  const home = await privateDir('omakase-answer-');
  await writeFile(join(home, '.visit-tab'), 'agent-1');
  const chromium = await fakeChromium(t, 'https://bank.example/verify', pageShowing({ names: [[QUESTION]], texts: [] }));
  await answerOn(home, chromium.url, SAVED);
  const { runInNewContext } = await import('node:vm');

  const bank = answerPage();
  const { names, texts } = JSON.parse(JSON.stringify(runInNewContext(chromium.expressions[0], bank.context)));
  assert.deepEqual({ names, texts }, { names: [[QUESTION]], texts: [] });
  assert.deepEqual({ ...runInNewContext(chromium.expressions[1], bank.context) }, { sent: true });
  const field = bank.fields[2];
  assert.deepEqual([field.type, field.typed, field.events, field.sent], ['password', ANSWER, ['input', 'change'], true]);

  const moved = answerPage('evil.test');
  assert.equal(runInNewContext(chromium.expressions[1], moved.context), null);
  assert.equal(moved.fields.some(each => each.typed), false);
});

// answer.mjs counts only a box a person can type in: a disabled or read-only
// box is never read as the answer's field, nor written.
test('in the page, a disabled or read-only box is never the answer\'s field', async t => {
  const home = await privateDir('omakase-answer-');
  await writeFile(join(home, '.visit-tab'), 'agent-1');
  const chromium = await fakeChromium(t, 'https://bank.example/verify', pageShowing({ names: [[QUESTION]], texts: [] }));
  await answerOn(home, chromium.url, SAVED);
  const { runInNewContext } = await import('node:vm');
  for (const lock of ['disabled', 'readOnly']) {
    // A locked box before the question's: the answer goes into the question's box alone.
    const before = answerPage();
    const locked = new before.context.HTMLInputElement('text', 'Locked one');
    locked[lock] = true;
    before.fields.splice(2, 0, locked);
    assert.deepEqual(JSON.parse(JSON.stringify(runInNewContext(chromium.expressions[0], before.context))).names, [[QUESTION]], lock);
    assert.deepEqual({ ...runInNewContext(chromium.expressions[1], before.context) }, { sent: true }, lock);
    assert.deepEqual([locked.typed, before.fields[3].typed], [undefined, ANSWER], lock);

    // The question's own box locked: no field to answer in, and nothing written.
    const own = answerPage();
    own.fields[2][lock] = true;
    assert.deepEqual(JSON.parse(JSON.stringify(runInNewContext(chromium.expressions[0], own.context))).names, [], lock);
    assert.equal(runInNewContext(chromium.expressions[1], own.context), null, lock);
    assert.equal(own.fields.some(each => each.typed), false, lock);
  }
});

test('the page rechecks the question and field before writing or sending', async t => {
  const home = await privateDir('omakase-answer-');
  await writeFile(join(home, '.visit-tab'), 'agent-1');
  const chromium = await fakeChromium(t, 'https://bank.example/verify', pageShowing({ names: [[QUESTION]], texts: [] }));
  await answerOn(home, chromium.url, SAVED);
  const { runInNewContext } = await import('node:vm');

  const changes = {
    question: page => { page.fields[2].labels[0].innerText = 'Your first pet?'; },
    association: page => { page.fields[2].labels = []; page.context.document.body.querySelectorAll = () => [{ children: [], innerText: QUESTION, getClientRects: () => [{}] }]; },
    duplicate: page => { page.fields.push(new page.context.HTMLInputElement('text', QUESTION)); },
    reordered: page => { page.fields.unshift(new page.context.HTMLInputElement('text', 'Username')); },
    id: page => { page.fields[2].id = 'replacement'; },
    name: page => { page.fields[2].name = 'replacement'; },
    type: page => { page.fields[2].type = 'search'; },
    hidden: page => { page.fields[2].shown = false; },
    disabled: page => { page.fields[2].disabled = true; },
    readonly: page => { page.fields[2].readOnly = true; },
    form: page => { page.fields[2].form = null; },
    action: page => { page.fields[2].form.action = 'https://bank.example/other'; },
    method: page => { page.fields[2].form.method = 'get'; },
    formId: page => { page.fields[2].form.id = 'replacement'; },
    formName: page => { page.fields[2].form.name = 'replacement'; },
    address: page => { page.context.location.pathname = '/other'; }
  };
  for (const [name, change] of Object.entries(changes)) {
    const page = answerPage();
    change(page);
    assert.equal(runInNewContext(chromium.expressions[1], page.context), null, name);
    assert.equal(page.fields.some(field => field.typed !== undefined || field.sent || field.events.length), false, `${name}: no value, event or submission`);
    assert.equal(page.fields[2].type === 'password', false, `${name}: not even the type was changed`);
  }

  const equivalent = answerPage();
  equivalent.fields[2].labels[0].innerText = '  WHAT was the NAME\n of your FIRST school?  ';
  assert.deepEqual({ ...runInNewContext(chromium.expressions[1], equivalent.context) }, { sent: true }, 'case and spacing still match on the final check');
});

test('VF3 when the fill exits without an answer, the reason it gave on stderr reaches the tool result', async () => {
  const { api } = screen({ ok: true, filled: ['password'], url: SITE });
  const exec = api.env.exec;
  api.env.exec = async (argv, options) => {
    if (argv[2] !== '--screen-fill') return exec(argv, options);
    options.onOutput('The browser\'s DevTools did not answer (status 503).\n', {}, { stream: 'stderr' });
    return { ok: true, value: { exitCode: 3 } };
  };
  const result = await fillSignIn(async () => secret(), CALL, STEP, api, {});
  assert.equal(result.isError, true);
  assert.match(text(result), /DevTools did not answer \(status 503\)/);
});

test('a fill that exits without an answer passes on only its own worded reason: no other line it printed reaches the tool result', async () => {
  const { api } = screen({ ok: true, filled: ['password'], url: SITE });
  const exec = api.env.exec;
  api.env.exec = async (argv, options) => {
    if (argv[2] !== '--screen-fill') return exec(argv, options);
    options.onOutput('{"username":"someone@example.test","password":"hunter2-example"}\n', {}, { stream: 'stderr' });
    return { ok: true, value: { exitCode: 3 } };
  };
  const result = await fillSignIn(async () => secret(), CALL, STEP, api, {});
  assert.equal(result.isError, true);
  assert.doesNotMatch(text(result), /hunter2-example/);
  assert.equal(text(result), 'The screen\'s browser did not answer. Open the sign-in page with visit_website, then ask again.');
});

test('answer.mjs logs non-ENOENT TAB_FILE read failures safely without leaking answers, questions or hosts', async t => {
  const home = await privateDir('omakase-answer-err-');
  await mkdir(join(home, '.visit-tab'));
  const chromium = await fakeChromium(t, 'https://bank.example/verify', pageShowing({ names: [[QUESTION]], texts: [] }));

  const result = await answerOn(home, chromium.url, SAVED);
  assert.equal(result.code, 0);
  assert.match(result.reply.error, /Open the sign-in page with visit_website first/);
  assert.match(result.stderr, /answer: failed to read tab file \(EISDIR\)/);
  for (const sensitive of [ANSWER, OTHER, QUESTION, 'bank.example']) {
    assert.equal(result.stderr.includes(sensitive), false, `stderr leaked ${sensitive}`);
    assert.equal(result.stdout.includes(sensitive), false, `stdout leaked ${sensitive}`);
  }

  const emptyHome = await privateDir('omakase-answer-enoent-');
  const empty = await answerOn(emptyHome, chromium.url, SAVED);
  assert.equal(empty.code, 0);
  assert.equal(empty.stderr, '');
});

test('sign-in logs redeem and helper failures safely without leaking passwords, answers or origins', async t => {
  const errors = [];
  t.mock.method(console, 'error', line => errors.push(String(line)));

  const redeemErr = await fillSignIn(
    async () => { throw Object.assign(new Error(`boom ${PASSWORD} ${SITE}`), { status: 503 }); },
    CALL, STEP, screen({}).api, {}
  );
  assert.equal(redeemErr.isError, true);
  assert.ok(errors.some(line => /sign-in: redeem failed \(Error HTTP 503\)/.test(line)), errors.join('\n'));

  const qAns = 'secret-pet-name-99';
  const qStep = { step: 'security_question', browser: 'screen' };
  const qRedeemErr = await fillSignIn(
    async () => { throw Object.assign(new Error(`boom ${qAns} ${SITE}`), { status: 502 }); },
    CALL, qStep, screen({}).api, {}
  );
  assert.equal(qRedeemErr.isError, true);
  assert.ok(errors.some(line => /sign-in: security-question redeem failed \(Error HTTP 502\)/.test(line)), errors.join('\n'));

  const badQHelperApi = { env: { id: 'sprites:s1', onScreen: async (_argv, opts) => { opts.onOutput(`{bad-${qAns}`, {}, { stream: 'stdout' }); return { ok: true, value: { exitCode: 0 } }; } } };
  const qParseErr = await fillSignIn(async () => ({ site: SITE, answers: [{ question: 'q', answer: qAns }] }), CALL, qStep, badQHelperApi, {});
  assert.equal(qParseErr.isError, true);
  assert.ok(errors.some(line => /sign-in: question helper parse failed \(SyntaxError\)/.test(line)), errors.join('\n'));

  const badScreenApi = screen({}).api;
  const origExec = badScreenApi.env.exec;
  badScreenApi.env.exec = async (argv, opts, ctx) => {
    if (argv[2] === '--screen-fill') { opts.onOutput(`{bad-${PASSWORD}`, {}, { stream: 'stdout' }); return { ok: true, value: { exitCode: 0 } }; }
    return origExec(argv, opts, ctx);
  };
  const screenErr = await fillSignIn(async () => secret(), CALL, STEP, badScreenApi, {});
  assert.equal(screenErr.isError, true);
  assert.ok(errors.some(line => /sign-in: screen helper failed \(SyntaxError\)/.test(line)), errors.join('\n'));
  assert.equal(errors.some(line => line.includes(PASSWORD) || line.includes(qAns) || line.includes(SITE)), false, errors.join('\n'));
});
