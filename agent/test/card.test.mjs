// Fictional payment through the actual sidecar and guest commands. Only the
// transport and Chromium's DevTools endpoint are stand-ins; no card provider.
import assert from 'node:assert/strict';
import test from 'node:test';
import { createServer } from 'node:http';
import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { writeFile } from 'node:fs/promises';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { runInNewContext } from 'node:vm';
import { WebSocketServer } from 'ws';
import { fillCard } from '../card.mjs';
import { paymentCheck } from '../guest/payment-target.mjs';
import { privateDir } from './processes.mjs';

const PAY = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest', 'pay.mjs');
const NUMBER = 'FICTIONAL-NOT-A-CARD', CVC = 'fictional-cvc';
const ORIGIN = 'https://shop.example.com';
const CHECKOUT = `${ORIGIN}/checkout`;
const CARD = { site: 'shop.example.com', number: NUMBER, cvc: CVC, exp_month: 12, exp_year: 2030, name: 'Example Person', postal_code: '94110' };
const CALL = { actorId: '1', workspaceId: '2', conversationId: '3', taskId: 7, callId: 'toolu_1', tool: 'pay_by_card', arguments: { checkout_url: CHECKOUT } };
const RESULT = { paying: '$24.50', card: 'Fictional card', site: 'shop.example.com' };
const text = result => result.output.map(part => part.text).join('');
const secretIn = value => [NUMBER, CVC].some(secret => JSON.stringify(value).includes(secret));

function sprite(screen) {
  const runs = [];
  return { runs, api: { env: { id: 'sprites:fictional-b1-c3', async onScreen(argv, options) {
    runs.push({ argv, env: options.env });
    const { reply, code = 0 } = await screen(argv[2], options.env);
    if (reply) options.onOutput(JSON.stringify(reply), {}, { stream: 'stdout' });
    return { ok: true, value: { exitCode: code } };
  }, exec() { throw new Error('do not fall back to the agent shell'); } } } };
}

const valid = { ok: true, check: paymentCheck, proof: 'a'.repeat(64) };

test('no card lookup when the screen cannot prove its foreground document', async () => {
  for (const reply of [{ ok: false }, { ...valid, check: 'older' }, { ...valid, proof: '' }, null]) {
    const { api, runs } = sprite(async () => ({ reply }));
    let reads = 0;
    const result = await fillCard(async () => { reads++; return CARD; }, CALL, RESULT, api, {});
    assert.equal(result.isError, true);
    assert.equal(reads, 0, 'the screen must be checked before the one-time card is fetched');
    assert.deepEqual(runs.map(run => run.argv[2]), ['--checkout-check']);
    assert.equal(secretIn(runs), false);
  }
});

test('the card goes to the pay command environment, never its arguments or the model result', async () => {
  const { runs, api } = sprite(async mode => ({ reply: mode === '--checkout-check' ? valid :
    { ok: true, filled: ['number', 'expiry', 'security code'], url: CHECKOUT } }));
  const asked = [];
  const result = await fillCard(async data => { asked.push(data); return CARD; }, CALL, RESULT, api, {});
  assert.deepEqual(asked, [{ actorId: '1', workspaceId: '2', conversationId: '3', taskId: 7, callId: 'toolu_1' }]);
  assert.deepEqual(runs[0], { argv: ['node', '/opt/agent/pay.mjs', '--checkout-check'], env: { AGENT_PAYMENT_ORIGIN: ORIGIN } });
  assert.deepEqual(runs[1], runs[0]);
  assert.deepEqual(runs[2].argv, ['node', '/opt/agent/pay.mjs', '--checkout-fill']);
  assert.deepEqual(Object.keys(runs[2].env), ['AGENT_PAYMENT_FILL']);
  assert.deepEqual(JSON.parse(runs[2].env.AGENT_PAYMENT_FILL), { origin: ORIGIN, proof: valid.proof, card: { number: NUMBER,
    cvc: CVC, expMonth: 12, expYear: 2030, name: 'Example Person', postalCode: '94110' } });
  assert.equal(result.isError, undefined);
  assert.match(text(result), /^Typed Fictional card \(number, expiry, security code\) into the checkout on https:\/\/shop\.example\.com\/checkout, for \$24\.50\./);
  assert.equal(secretIn(result), false);
});

test('a used card or no screen is an error with no card or second fetch', async () => {
  const screen = sprite(async () => ({ reply: valid }));
  const used = await fillCard(async () => { throw new Error(`rails_callback_failed ${NUMBER}`); }, CALL, RESULT, screen.api, {});
  assert.equal(used.isError, true);
  assert.match(text(used), /already typed in once/);
  assert.equal(screen.runs.length, 1);

  for (const id of ['local', 'sprites:old']) {
    const local = await fillCard(() => assert.fail('no lookup'), CALL, RESULT, { env: { id } }, {});
    assert.match(text(local), /no screen/);
  }
  assert.equal(secretIn(used), false);
});

const BROWSER = '/devtools/browser/fictional';
const TAB = 'agent-1';
const ROOT = 'top/first';

// Only the remembered document is authorized. Fake CDP can still list that
// same tab ID after navigation, a browser restart, or a switch of foreground.
async function fakeChromium(t, answers = {}, beside = {}) {
  const sent = [];
  const state = { href: CHECKOUT, loader: 'first', focus: true, visible: true, browser: BROWSER, eligible: true };
  let port;
  const server = createServer((request, response) => {
    const send = value => response.end(JSON.stringify(value));
    if (request.url === '/json/list') return send([{ id: TAB, type: 'page', url: state.href, webSocketDebuggerUrl: `ws://127.0.0.1:${port}/devtools/page/${TAB}` }]);
    if (request.url === '/json/version') return send({ webSocketDebuggerUrl: `ws://127.0.0.1:${port}${state.browser}` });
    response.writeHead(404).end();
  });
  const sockets = new WebSocketServer({ server });
  sockets.on('connection', socket => socket.on('message', raw => {
    const { id, method, params, sessionId } = JSON.parse(raw);
    const reply = result => socket.send(JSON.stringify({ id, result, ...(sessionId ? { sessionId } : {}) }));
    if (method === 'Target.setAutoAttach') {
      reply({});
      if (!sessionId) socket.send(JSON.stringify({ method: 'Target.attachedToTarget', params: { sessionId: 'card-frame', targetInfo: { type: 'iframe' } } }));
    } else if (method === 'Page.getFrameTree') {
      reply(sessionId ? { frameTree: { frame: { id: 'card', loaderId: 'stripe' } } } :
        { frameTree: { frame: { id: 'top', loaderId: state.loader }, childFrames: [{ frame: { id: 'own', loaderId: 'first' } }] } });
    } else if (method === 'Page.createIsolatedWorld') {
      if (params.worldName === 'agent-payment-check') return reply({ executionContextId: 99 });
      const contextId = { top: 1, own: 2, card: 3 }[params.frameId];
      socket.send(JSON.stringify({ method: 'Runtime.executionContextCreated', sessionId,
        params: { context: { id: contextId, uniqueId: params.frameId, auxData: { frameId: params.frameId } } } }));
      reply({ executionContextId: contextId });
    } else if (method === 'Runtime.evaluate') {
      if (params.contextId === 99) return reply({ result: { value: [state.href, state.visible ? 'visible' : 'hidden', state.focus, state.opaque ? 'null' : new URL(state.href).origin] } });
      if (!params.expression.includes(NUMBER)) return reply({ result: { value: state.eligible } });
      const second = params.expression.endsWith(', true)');
      sent.push({ frame: params.uniqueContextId, second, expression: params.expression });
      reply({ result: { value: (second ? beside : answers)[params.uniqueContextId] ?? null } });
    } else reply({});
  }));
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  port = server.address().port;
  t.after(() => new Promise(resolve => { sockets.close(); server.close(resolve); server.closeAllConnections?.(); }));
  const home = await privateDir('omakase-pay-');
  const proof = createHash('sha256').update(JSON.stringify([`ws://127.0.0.1:${port}${BROWSER}`, TAB, ROOT, CHECKOUT])).digest('hex');
  await writeFile(join(home, '.visit-tab'), TAB);
  await writeFile(join(home, '.visit-payment-tab'), proof);
  const screen = sprite((mode, vars) => new Promise((resolve, reject) => {
    execFile(process.execPath, [PAY, mode], { env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: `http://127.0.0.1:${port}`, ...vars } },
      (error, stdout, stderr) => {
        try {
          assert.equal(secretIn(stdout) || secretIn(stderr), false);
          resolve({ code: error?.code ?? 0, reply: stdout ? JSON.parse(stdout) : null });
        } catch (error) { reject(error); }
      });
  }));
  return { home, state, sent, ...screen };
}

test('the guest fills only the visited foreground checkout and its eligible frames', async t => {
  const screen = await fakeChromium(t, { top: [], card: ['number', 'expiry', 'security code'] }, { top: ['name', 'postal code'] });
  let reads = 0;
  const result = await fillCard(async () => {
    reads++;
    assert.deepEqual(screen.runs.map(run => run.argv[2]), ['--checkout-check']);
    assert.deepEqual(screen.sent, [], 'the browser saw no card during the check');
    return CARD;
  }, CALL, RESULT, screen.api, {});
  assert.equal(result.isError, undefined, text(result));
  assert.equal(reads, 1);
  assert.match(text(result), /number, expiry, security code, name, postal code/);
  assert.deepEqual(screen.sent.map(it => `${it.frame}${it.second ? ' beside' : ''}`), ['top', 'own', 'card', 'top beside', 'own beside', 'card beside']);
});

test('the guest refuses a stale tab, other browser, wrong origin or unverified foreground before lookup', async t => {
  for (const condition of [{ focus: false }, { visible: false }, { opaque: true }, { loader: 'second' }, { browser: '/devtools/browser/new' },
    { href: 'https://shop.example.com:444/checkout' }, { href: 'https://pay.shop.example.com/checkout' },
    { href: 'http://shop.example.com/checkout' }, { href: `${ORIGIN}/other` }]) {
    const screen = await fakeChromium(t);
    Object.assign(screen.state, condition);
    let reads = 0;
    const result = await fillCard(async () => { reads++; return CARD; }, CALL, RESULT, screen.api, {});
    assert.equal(result.isError, true, JSON.stringify(condition));
    assert.equal(reads, 0);
    assert.deepEqual(screen.sent, []);
    assert.deepEqual(screen.runs.map(run => run.argv[2]), ['--checkout-check']);
  }
});

test('a document change during lookup sends no card to the guest and does not retry', async t => {
  const screen = await fakeChromium(t, { top: ['number'] });
  let reads = 0;
  const result = await fillCard(async () => { reads++; screen.state.loader = 'second'; return CARD; }, CALL, RESULT, screen.api, {});
  assert.equal(result.isError, true);
  assert.equal(reads, 1);
  assert.deepEqual(screen.sent, []);
  assert.deepEqual(screen.runs.map(run => run.argv[2]), ['--checkout-check', '--checkout-check']);
  assert.equal(secretIn(screen.runs), false);
});

test('the guest checks again before typing even if the tab moved after the final probe', async t => {
  const screen = await fakeChromium(t, { top: ['number'] });
  const { env } = screen.api;
  const run = env.onScreen;
  env.onScreen = (argv, ...rest) => {
    if (argv[2] === '--checkout-fill') screen.state.focus = false;
    return run(argv, ...rest);
  };
  const result = await fillCard(async () => CARD, CALL, RESULT, screen.api, {});
  assert.equal(result.isError, true);
  assert.deepEqual(screen.runs.map(run => run.argv[2]), ['--checkout-check', '--checkout-check', '--checkout-fill']);
  assert.deepEqual(screen.sent, []);
});

test('a missing or different remembered tab cannot fetch a card', async t => {
  const screen = await fakeChromium(t);
  for (const [marker, contents] of [['.visit-tab', 'different-tab'], ['.visit-payment-tab', '']]) {
    await writeFile(join(screen.home, '.visit-tab'), TAB);
    await writeFile(join(screen.home, marker), contents);
    const result = await fillCard(() => assert.fail('no lookup'), CALL, RESULT, screen.api, {});
    assert.equal(result.isError, true);
    assert.deepEqual(screen.sent, []);
  }
});

test('only approved fields are typed, masked and never submitted in the frame', async t => {
  const screen = await fakeChromium(t);
  const result = await fillCard(async () => CARD, CALL, RESULT, screen.api, {});
  assert.match(text(result), /no card field/);
  const expression = screen.sent[0].expression;

  const frame = (href, ancestors = [], { beside = false, extra = [], focused = true } = {}) => {
    class HTMLInputElement {
      constructor(attributes) {
        Object.assign(this, { disabled: false, readOnly: false, autocomplete: '', name: '', id: '', placeholder: '', maxLength: -1,
          events: [], style: { masked: false, setProperty: (name, value) => { if (name === '-webkit-text-security') this.style.masked = value; } } }, attributes);
      }
      getAttribute() { return null; }
      getClientRects() { return this.hidden ? [] : [{}]; }
      dispatchEvent(event) { this.events.push(event.type); }
    }
    class HTMLSelectElement {}
    Object.defineProperty(HTMLInputElement.prototype, 'value', { configurable: true, get() { return this.typed ?? ''; }, set(value) { this.typed = value; } });
    const fields = [new HTMLInputElement({ autocomplete: 'cc-number' }), new HTMLInputElement({ autocomplete: 'cc-exp', placeholder: 'MM / YY', maxLength: 7 }),
      new HTMLInputElement({ name: 'cvc' }), new HTMLInputElement({ autocomplete: 'cc-number', hidden: true }), new HTMLInputElement({ name: 'email' }),
      ...extra.map(attributes => new HTMLInputElement(attributes))];
    const location = Object.assign(new URL(href), { ancestorOrigins: ancestors });
    const context = { location, origin: location.origin, HTMLInputElement, HTMLSelectElement, Event: class { constructor(type) { this.type = type; } },
      document: { querySelectorAll: () => fields, visibilityState: 'visible', hasFocus: () => focused } };
    return { fields, filled: runInNewContext(beside ? expression.replace(/, false\)$/, ', true)') : expression, context) };
  };

  const own = frame(CHECKOUT);
  assert.deepEqual([...own.filled], ['number', 'expiry', 'security code']);
  assert.deepEqual(own.fields.map(field => field.typed), [NUMBER, '12 / 30', CVC, undefined, undefined]);
  assert.deepEqual(own.fields.slice(0, 3).map(field => field.style.masked), ['disc', 'disc', 'disc']);
  assert.deepEqual([...own.fields[0].events], ['input', 'change']);

  const around = frame(CHECKOUT, [], { beside: true,
    extra: [{ autocomplete: 'shipping postal-code' }, { autocomplete: 'cc-name' }, { autocomplete: 'billing postal-code' }] });
  assert.deepEqual([...around.filled], ['name', 'postal code']);
  assert.deepEqual(around.fields.map(field => field.typed), [undefined, undefined, undefined, undefined, undefined, undefined, 'Example Person', '94110']);
  assert.equal(around.fields[6].style.masked, false);

  const provider = frame('https://js.payments.example.net/card-frame', [ORIGIN]);
  assert.deepEqual([...provider.filled], ['number', 'expiry', 'security code']);

  for (const [href, ancestors, focused] of [['https://js.payments.example.net/card-frame', ['https://pay.shop.example.com']],
    ['https://js.payments.example.net/card-frame', ['https://elsewhere.test', ORIGIN]],
    ['http://js.payments.example.net/card-frame', [ORIGIN]], ['http://shop.example.com/checkout', []], [CHECKOUT, [], false]]) {
    const moved = frame(href, ancestors, { focused });
    assert.equal(moved.filled, null, `${href} in ${ancestors}`);
    assert.equal(moved.fields.some(field => field.typed), false);
  }
});

test('card helper, card redeem and pay.mjs failures log safely without leaking card fields, proof or origin', async t => {
  const errors = [];
  t.mock.method(console, 'error', line => errors.push(String(line)));
  const badJsonApi = { env: { id: 'sprites:f1', async onScreen(_argv, options) {
    options.onOutput(`not-json-${NUMBER}-${CVC}`, {}, { stream: 'stdout' });
    return { ok: true, value: { exitCode: 0 } };
  } } };
  const checkFailed = await fillCard(async () => CARD, CALL, RESULT, badJsonApi, {});
  assert.equal(checkFailed.isError, true);
  assert.ok(errors.some(line => /card: pay helper --checkout-check failed \(SyntaxError\)/.test(line)), errors.join('\n'));

  const screen = await fakeChromium(t);
  errors.length = 0;
  const redeemFailed = await fillCard(async () => {
    throw Object.assign(new Error(`redeem error ${NUMBER} ${CVC} ${ORIGIN}`), { status: 503 });
  }, CALL, RESULT, screen.api, {});
  assert.equal(redeemFailed.isError, true);
  assert.ok(errors.some(line => /card: redeem failed \(Error HTTP 503\)/.test(line)), errors.join('\n'));
  assert.equal(errors.some(line => secretIn(line) || line.includes(ORIGIN)), false, errors.join('\n'));

  const deadServer = createServer((_request, response) => response.writeHead(500).end('nope'));
  await new Promise(resolve => deadServer.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => deadServer.close(resolve)));
  const runPay = (mode, vars, port) => new Promise(resolve => {
    execFile(process.execPath, [PAY, mode], {
      env: { PATH: '/usr/bin:/bin', HOME: screen.home, AGENT_CDP: `http://127.0.0.1:${port}`, ...vars }
    }, (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout, stderr }));
  });
  const { readFile } = await import('node:fs/promises');
  const proof = await readFile(join(screen.home, '.visit-payment-tab'), 'utf8');
  const disc = await runPay('--checkout-check', { AGENT_PAYMENT_ORIGIN: ORIGIN }, deadServer.address().port);
  assert.match(disc.stderr, /pay: DevTools discovery failed \(Error\)/);
  assert.equal(secretIn(disc.stderr) || disc.stderr.includes(ORIGIN) || disc.stderr.includes(proof), false, disc.stderr);

  const wsDrop = createServer((request, response) => {
    if (request.url === '/json/list') return void response.end(JSON.stringify([{ id: TAB, type: 'page', url: CHECKOUT, webSocketDebuggerUrl: `ws://127.0.0.1:${wsDrop.address().port}/devtools/page/${TAB}` }]));
    if (request.url === '/json/version') return void response.end(JSON.stringify({ webSocketDebuggerUrl: `ws://127.0.0.1:${wsDrop.address().port}${BROWSER}` }));
    response.writeHead(404).end();
  });
  const ws = new WebSocketServer({ server: wsDrop });
  ws.on('connection', socket => socket.on('message', raw => {
    const { id } = JSON.parse(raw);
    socket.send(JSON.stringify({ id, error: { message: `cdp_denied ${NUMBER}` } }));
  }));
  await new Promise(resolve => wsDrop.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => { ws.close(); wsDrop.close(resolve); wsDrop.closeAllConnections?.(); }));
  const fillFail = await runPay('--checkout-fill', { AGENT_PAYMENT_FILL: JSON.stringify({ origin: ORIGIN, proof, card: CARD }) }, wsDrop.address().port);
  assert.match(fillFail.stderr, /pay: checkout fill failed \(Error\)/);
  assert.equal(secretIn(fillFail.stderr) || fillFail.stderr.includes(ORIGIN) || fillFail.stderr.includes(proof), false, fillFail.stderr);
});

test('pay --checkout-fill refuses malformed AGENT_PAYMENT_FILL without logging payload text', async () => {
  const home = await privateDir('omakase-pay-malformed-');
  const sentinel = '0000-card-token';
  for (const [payload, leakedPrefix] of [[`x${sentinel}`, sentinel], [`x${NUMBER}`, NUMBER.slice(0, 9)]]) {
    const result = await new Promise(resolve => {
      execFile(process.execPath, [PAY, '--checkout-fill'], {
        env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: 'http://127.0.0.1:1', AGENT_PAYMENT_FILL: payload }
      }, (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout, stderr }));
    });
    assert.equal(result.code, 0);
    assert.deepEqual(JSON.parse(result.stdout), { ok: false, error: 'The checkout tab, page, or HTTPS origin could not be verified.' });
    assert.match(result.stderr, /^pay: invalid payment payload \(SyntaxError\)\n$/);
    assert.equal(result.stderr.includes(leakedPrefix), false, result.stderr);
    assert.equal(secretIn(result.stderr), false, result.stderr);
  }
});
