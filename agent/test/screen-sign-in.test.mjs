// The normal extension and Rails callback client run the guest script against
// an in-memory CDP and form. No browser, sockets, vault or provider is started.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { runInNewContext } from 'node:vm';
import { agentExtension } from '../extensions.mjs';
import { railsCallbacks } from '../server.mjs';

const SITE = 'https://bank.example:8443/login';
const ALTERNATE = 'ACCOUNTS.bank.example:443/step';
const SECRET = { site: SITE, sites: [SITE, ALTERNATE], host: 'bank.example', username: 'maya', password: 'fictional-screen-password' };
const ORIGIN = new URL(SITE).origin;
const PREFIX = `/${'a'.repeat(32)}`;
const CDP = `http://127.0.0.1:9222${PREFIX}`;
const SCRIPT = readFileSync(new URL('../guest/fill.mjs', import.meta.url), 'utf8').replace(/^import .*;$/gm, '');
const text = reply => reply.output[0].text;

function form(url = SITE, { opaque = false, loaderId = 'document-1', boxes = [['username', 'text'], ['password', 'password']] } = {}) {
  // A box is typed into as the browser types: into the focused one, over what it held.
  const document = { querySelectorAll: () => inputs, activeElement: null };
  class HTMLInputElement {
    constructor(name, type) { Object.assign(this, { name, type, typed: '' }); }
    getAttribute() { return null; }
    closest() { return null; }
    focus() { document.activeElement = this; }
    select() {}
    getBoundingClientRect() { return { width: 80, height: 20, right: 80, bottom: 20 }; }
    dispatchEvent() {}
  }
  const inputs = boxes.map(([name, type]) => new HTMLInputElement(name, type));
  // A browser gives an extension's page its own origin, chrome-extension://<id>; Node's URL gives it none.
  const location = url.startsWith('chrome-extension://') ? { href: url, protocol: 'chrome-extension:', origin: url.match(/^chrome-extension:\/\/[^/]+/)[0],
    pathname: new URL(url).pathname } : new URL(url);
  const context = { location, origin: opaque ? 'null' : location.origin, document, HTMLInputElement,
    Event: class {}, getComputedStyle: () => ({}), scrollX: 0, scrollY: 0 };
  return { url, loaderId, context, insert: text => { if (document.activeElement) document.activeElement.typed = text; },
    values: () => inputs.map(input => input.typed) };
}

function fixture({ page = form(), marker = 'visit', authorizedTab = 'visit', screen = 'retained', result = {}, beforeSecret, args = {} } = {}) {
  const pages = { person: form(), visit: page, earlier: form() };
  const commands = [], messages = [], requests = [], secretRequests = [], redemption = [], shell = [], stderr = [];
  const targetURL = id => `ws://${new URL(CDP).host}${PREFIX}/devtools/page/${id}`;
  let front = 'person';
  class FakeSocket extends EventTarget {
    constructor(address) {
      super();
      this.target = address.split('/').at(-1);
      assert.equal(address, targetURL(this.target), 'only the protected page socket is contacted');
      queueMicrotask(() => this.dispatchEvent(new Event('open')));
    }
    send(raw) {
      const { id, method, params, sessionId } = JSON.parse(raw);
      const target = pages[this.target], frame = sessionId ? target.frame : target;
      const hasPassword = JSON.stringify(params ?? {}).includes(SECRET.password);
      messages.push({ method, target: this.target, hasPassword });
      let response = {};
      if (method === 'Target.setAutoAttach' && target.frame && !sessionId) {
        this.emit({ method: 'Target.attachedToTarget', params: { sessionId: 'iframe', targetInfo: { type: 'iframe' } } });
      } else if (method === 'Page.getFrameTree') {
        response = { frameTree: { frame: { id: sessionId ? 'iframe' : 'top', loaderId: frame.loaderId, url: frame.url } } };
      } else if (method === 'Page.createIsolatedWorld') {
        const frameId = sessionId ? 'iframe' : 'top', contextId = sessionId ? 2 : 1;
        this.emit({ method: 'Runtime.executionContextCreated', sessionId, params: { context: { id: contextId, name: 'agent-fill',
          uniqueId: `${frameId}/${frame.loaderId}`, auxData: { frameId } } } });
        response = { executionContextId: contextId };
      } else if (method === 'Runtime.evaluate') {
        if (target.stale) return this.emit({ id, error: { message: 'stale target' } });
        if (params.uniqueContextId && params.uniqueContextId !== `${sessionId ? 'iframe' : 'top'}/${frame.loaderId}`)
          return this.emit({ id, error: { message: 'old execution context' } });
        response = { result: { value: runInNewContext(params.expression, frame.context) } };
      } else if (method === 'Input.insertText') frame.insert(params.text);
      else if (method === 'Page.bringToFront') front = this.target;
      this.emit({ id, result: response });
    }
    emit(data) { queueMicrotask(() => this.dispatchEvent(new MessageEvent('message', { data: JSON.stringify(data) }))); }
    close() {}
  }
  const env = { id: 'sprites:test-screen', exec: (...args) => { shell.push(args); }, async onScreen(argv, options) {
    commands.push({ argv, env: options.env });
    assert.equal(argv[1], '/opt/agent/fill.mjs');
    let stdout = '', exitCode;
    const exited = new Error('exit');
    await runInNewContext(`(async () => { ${SCRIPT}\n })()`, {
      process: { env: { AGENT_CDP: CDP, AGENT_TAB: 'person', ...options.env }, argv: ['node', argv[1], ...argv.slice(2)],
        stdout: { write: value => { if (exitCode === undefined) stdout += value; } }, stderr: { write: value => { stderr.push(String(value)); } },
        exit(code) { exitCode ??= code; throw exited; } },
      readFile: async path => path.endsWith('/.visit-sign-in-tab') ? authorizedTab : marker ?? '',
      homedir: () => '/home/browser', join: (...parts) => parts.join('/'),
      fetch: async url => {
        requests.push(url);
        assert.equal(url, `${CDP}/json/list`);
        return { ok: true, json: async () => Object.entries(pages).map(([id, each]) => ({ id, url: each.url,
          type: each.type ?? 'page', webSocketDebuggerUrl: each.socket ?? targetURL(id) })) };
      },
      WebSocket: FakeSocket, URL, AbortSignal, clearTimeout,
      setTimeout: (fn, ms) => ms === 500 ? setTimeout(fn, 0) : setTimeout(fn, ms).unref()
    }).catch(error => { if (error !== exited) throw error; });
    if (stdout) options.onOutput(stdout, {}, { stream: 'stdout' });
    return { ok: true, value: { exitCode } };
  } };
  const controls = { pages, messages, shell, requests, commands, secretRequests, redemption, stderr,
    setMarker(id) { marker = id; }, front: () => front };
  const computer = screen === 'native' ? { provider: 'sprites' } : screen === 'none' ? { provider: 'ssh' } : { provider: 'ssh', retainedBrowser: true };
  const callbacks = railsCallbacks({ railsUrl: 'https://rails.invalid', railsToken: 'fictional-rails-token' }, async (url, request) => {
    const payload = JSON.parse(request.body);
    assert.equal(request.headers.authorization, 'Bearer fictional-rails-token');
    if (url.pathname === '/agent/invocations') {
      return Response.json({ status: 'done', fill: true, result: { signIn: 'Bank', site: SITE, sites: SECRET.sites, step: 'sign_in', screenCheck: 'exact-origin-v1', ...result } });
    }
    assert.equal(url.pathname, '/agent/sign_ins');
    redemption.push(payload);
    secretRequests.push({ messages: [...messages], requests: [...requests] });
    const response = beforeSecret?.(controls);
    return response === null ? Response.json({ error: 'sign_in_used' }, { status: 410 }) : Response.json({ ...SECRET, ...response });
  });
  const extension = agentExtension({ digest: 'screen-sign-in', computer, tools: [{ name: 'sign_in_with_saved_password',
    description: 'Use a saved sign-in', parameters: { type: 'object' } }] }, {
    ...callbacks, retainedScreen: async () => screen === 'missing' ? undefined : env, invokeRetries: 0, invokeRetryMs: 1
  });
  controls.run = () => extension.tools[0].execute({ name: 'Bank', ...args }, {
    env: screen === 'native' ? env : { id: 'ssh:office', exec: (...args) => { shell.push(args); } },
    conversationId: 3, taskId: 7, callId: 'toolu_1', now: Date.now,
    snapshot: async () => ({ actorId: '1', workspaceId: '2', requests: {} }), commit: async () => {}
  }, {});
  return controls;
}

for (const screen of ['retained', 'native']) test(`ordinary sign-in checks a ${screen} screen's authorized exact origin before reading`, async () => {
  const f = fixture({ screen });
  const reply = await f.run();
  assert.equal(reply.isError, undefined, text(reply));
  assert.equal(f.secretRequests.length, 1);
  assert.ok(f.secretRequests[0].messages.some(message => message.method === 'Runtime.evaluate'));
  assert.deepEqual(f.secretRequests[0].requests, [`${CDP}/json/list`]);
  assert.deepEqual(f.redemption, [{ actorId: '1', workspaceId: '2', conversationId: '3', taskId: 7, callId: 'toolu_1', screenCheck: 'exact-origin-v1' }]);
  assert.deepEqual(f.pages.visit.values(), [SECRET.username, SECRET.password]);
  assert.deepEqual(f.pages.person.values(), ['', '']);
  assert.deepEqual(f.pages.earlier.values(), ['', '']);
  assert.equal(f.front(), 'visit');
  assert.deepEqual(f.shell, []);
  assert.ok(!JSON.stringify(f.commands.map(each => each.argv)).includes(SECRET.password));
  assert.ok(!JSON.stringify(f.commands[0]).includes(SECRET.password));
  assert.ok(!text(reply).includes(SECRET.password));
});

const denials = {
  'wrong host': { page: form('https://elsewhere.example:8443/login') },
  'subdomain on the same port': { page: form('https://accounts.bank.example:8443/login') },
  'same host on a different port': { page: form('https://bank.example/login') },
  'same host and port without HTTPS': { page: form('http://bank.example:8443/login') },
  'same address in an opaque frame': { page: form(SITE, { opaque: true }) },
  'no permitted vault origin even with a display site': { result: { sites: [] } },
  'non-HTTPS vault address': { result: { sites: ['http://bank.example:8443/login'] } },
  'raw origin prefix lookalike': { page: form('https://bank.example.evil.test:8443/login') },
  'vault address contains user info': { result: { sites: ['https://reader@bank.example:8443/login'] } },
  'older Rails reply with a site but no binding contract': { result: { screenCheck: undefined } },
  'missing tab': { marker: '' },
  'closed tab': { marker: 'closed', authorizedTab: 'closed' },
  'stale, unresponsive tab': { page: { ...form(), stale: true } },
  'exact origin only in a tab visit_website did not open': { page: form('https://elsewhere.example/'), authorizedTab: '' },
  'unmarked visit tab on another origin': { page: form('https://elsewhere.example:8443/login'), authorizedTab: '' },
  'unmarked visit tab on the same host on a different port': { page: form('https://bank.example/login'), authorizedTab: '' },
  'unmarked visit tab over http': { page: form('http://bank.example:8443/login'), authorizedTab: '' },
  'unmarked visit tab on a look-alike origin': { page: form('https://bank.example.evil.test:8443/login'), authorizedTab: '' },
  'unmarked visit tab with only a frame on the exact origin': { page: { ...form('https://container.example/'), frame: form(SITE) }, authorizedTab: '' },
  'untrusted socket on the exact origin': { page: { ...form(), socket: 'ws://127.0.0.1:9222/devtools/page/visit' } },
  'missing retained screen': { screen: 'missing' },
  'headless browser hint without a screen': { screen: 'none', result: { browser: 'fictional' } }
};
for (const [name, options] of Object.entries(denials)) test(`ordinary sign-in makes zero secret reads: ${name}`, async () => {
  const f = fixture(options);
  const reply = await f.run();
  assert.deepEqual(f.secretRequests, [], text(reply));
  assert.equal(reply.isError, true, text(reply));
  assert.deepEqual(f.shell, []);
  for (const page of Object.values(f.pages)) assert.deepEqual(page.values(), ['', '']);
});

// Named password boxes (password_fields) are checked against the exact saved
// origin as the screen's own sign-in is, before the secret is read.
const NAMED = { args: { password_fields: ['#password'] }, result: { passwordFields: ['#password'] } };
test('named password boxes on the screen path read the secret on the exact saved origin', async () => {
  const f = fixture(NAMED);
  await f.run();
  assert.equal(f.secretRequests.length, 1);
  assert.deepEqual(f.redemption.map(each => each.screenCheck), ['exact-origin-v1']);
});
for (const name of ['subdomain on the same port', 'same host on a different port', 'same host and port without HTTPS'])
  test(`named password boxes on the screen path make zero secret reads: ${name}`, async () => {
    const f = fixture({ ...denials[name], ...NAMED });
    const reply = await f.run();
    assert.deepEqual(f.secretRequests, [], text(reply));
    assert.equal(reply.isError, true, text(reply));
    assert.deepEqual(f.shell, []);
    for (const page of Object.values(f.pages)) assert.deepEqual(page.values(), ['', '']);
  });

for (const [name, change] of Object.entries({
  'visit marker moves': f => f.setMarker('earlier'),
  'current tab disappears': f => { delete f.pages.visit; },
  'same tab and origin but a different document': f => { f.pages.visit = form(SITE, { loaderId: 'document-2' }); },
  'same tab and origin URL but an opaque document': f => { f.pages.visit = form(SITE, { opaque: true }); },
  'same tab goes to a different origin': f => { f.pages.visit = form('https://bank.example:9443/login'); },
  'same tab goes to a different saved origin': f => { f.pages.visit = form('https://accounts.bank.example/login'); }
})) test(`ordinary sign-in does not fill after the probe if the ${name}`, async () => {
  const f = fixture({ beforeSecret: change });
  const reply = await f.run();
  assert.equal(f.secretRequests.length, 1);
  assert.equal(reply.isError, true, text(reply));
  assert.equal(f.messages.some(message => message.hasPassword), false, 'no password reaches CDP after a changed target');
  for (const page of Object.values(f.pages)) assert.deepEqual(page.values(), ['', '']);
});

// A same-tab redirect or a link followed in visit_website's tab lands on the
// saved origin without a visit there: the sign-in mark is empty, or another tab's.
for (const authorizedTab of ['', 'earlier']) test(`ordinary sign-in fills visit_website's tab after a redirect into the exact saved origin (mark ${JSON.stringify(authorizedTab)})`, async () => {
  const f = fixture({ authorizedTab });
  const reply = await f.run();
  assert.equal(reply.isError, undefined, text(reply));
  assert.equal(f.secretRequests.length, 1);
  assert.deepEqual(f.pages.visit.values(), [SECRET.username, SECRET.password]);
  assert.deepEqual(f.pages.person.values(), ['', '']);
  assert.deepEqual(f.pages.earlier.values(), ['', '']);
});

test('ordinary sign-in accepts a canonical origin saved as a secondary bare address', async () => {
  const page = form('https://accounts.bank.example/login');
  const f = fixture({ page });
  const reply = await f.run();
  assert.equal(reply.isError, undefined, text(reply));
  assert.equal(f.secretRequests.length, 1);
  assert.deepEqual(page.values(), [SECRET.username, SECRET.password]);
});

test('ordinary sign-in fills only the exact-origin frame of the checked tab', async () => {
  const page = form('https://container.example/');
  page.frame = form(`${ORIGIN}/embedded`);
  const f = fixture({ page });
  const reply = await f.run();
  assert.equal(reply.isError, undefined, text(reply));
  assert.deepEqual(page.values(), ['', '']);
  assert.deepEqual(page.frame.values(), [SECRET.username, SECRET.password]);
});

test('ordinary sign-in refuses a redemption that comes back with a different exact origin', async () => {
  const f = fixture({ beforeSecret: () => ({ sites: ['https://bank.example:9443/login', ALTERNATE] }) });
  const reply = await f.run();
  assert.equal(f.secretRequests.length, 1);
  assert.equal(reply.isError, true, text(reply));
  assert.equal(f.commands.length, 1);
  assert.deepEqual(f.pages.visit.values(), ['', '']);
});

test('ordinary sign-in never sends a fill when the vault metadata changes during the read', async () => {
  const f = fixture({ beforeSecret: () => null });
  const reply = await f.run();
  assert.equal(f.secretRequests.length, 1);
  assert.equal(reply.isError, true, text(reply));
  assert.equal(f.commands.length, 1);
  assert.equal(f.messages.some(message => message.hasPassword), false);
  assert.deepEqual(f.pages.visit.values(), ['', '']);
});

// The vault's own browser extension (Passbolt's, by its Chrome Web Store id) keeps its passphrase box in its
// own frame, on its own origin, inside the vault site's page. That frame alone is filled, and only in a page
// on the saved origin itself.
const VAULT_EXTENSION = 'chrome-extension://didegimhafipceonhjepacocaffmoppf';
const PASSPHRASE = [['passphrase', 'password']];
const vaultPage = (top, frame) => ({ ...form(top, { boxes: [] }), frame: form(frame, { boxes: PASSPHRASE }) });

test('on the saved origin, the vault extension\'s own frame is filled, and the secret is never said', async () => {
  const page = vaultPage(SITE, `${VAULT_EXTENSION}/data/passbolt-iframe-login.html`);
  const f = fixture({ page });
  const reply = await f.run();
  assert.equal(reply.isError, undefined, text(reply));
  assert.deepEqual(page.frame.values(), [SECRET.password]);
  for (const said of [text(reply), JSON.stringify(f.commands.map(each => each.argv)), JSON.stringify(f.commands[0]), f.stderr.join('')])
    assert.ok(!said.includes(SECRET.password));
  assert.deepEqual(f.messages.filter(message => message.hasPassword).map(message => message.method), ['Input.insertText'], 'typed by the browser, once');
});

for (const [name, page] of Object.entries({
  'another extension\'s frame on the saved origin': vaultPage(SITE, 'chrome-extension://abcdefghijklmnopabcdefghijklmnop/box.html'),
  'another site\'s frame on the saved origin': vaultPage(SITE, 'https://other.example.test/box'),
  'the vault extension\'s frame in a page on another origin': vaultPage('https://elsewhere.example.test/', `${VAULT_EXTENSION}/box.html`)
})) test(`a saved sign-in fills nothing in ${name}`, async () => {
  const f = fixture({ page });
  const reply = await f.run();
  assert.equal(reply.isError, true, text(reply));
  assert.deepEqual(page.frame.values(), ['']);
  assert.equal(f.messages.some(message => message.hasPassword), false);
});
