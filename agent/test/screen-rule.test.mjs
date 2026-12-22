// One rule for every tool whose answer goes to the screen's browser (Rails'
// Tool.on_screen?: a saved sign-in's fill, a card's): it acts on the screen
// the agent's computer has. On a configured SSH computer that keeps its old
// Sprite for the screen, that is the Sprite `desktop` shows, as `browser`;
// never the SSH computer, where the agent's own processes would see the
// secret. With no screen, nothing runs anywhere.
import assert from 'node:assert/strict';
import test from 'node:test';
import { readFileSync } from 'node:fs';
import { agentExtension } from '../extensions.mjs';

const SITE = 'https://bank.example/login';
const CHECK = 'exact-origin-v1';
const FILLS = {
  sign_in_with_saved_password: {
    reply: { fill: true, result: { signIn: 'Bank', sites: [SITE], screenCheck: CHECK } },
    commands: [['node', '/opt/agent/fill.mjs', '--screen-tab'], ['node', '/opt/agent/fill.mjs', '--screen-fill']],
    environment: [['AGENT_SCREEN_ORIGINS'], ['AGENT_SCREEN_SIGN_IN']]
  },
  pay_by_card: { reply: { pay: true, result: { card: 'Fictional card', site: 'bank.example' } },
    commands: [['node', '/opt/agent/pay.mjs', '--checkout-check'], ['node', '/opt/agent/pay.mjs', '--checkout-check'], ['node', '/opt/agent/pay.mjs', '--checkout-fill']],
    environment: [['AGENT_PAYMENT_ORIGIN'], ['AGENT_PAYMENT_ORIGIN'], ['AGENT_PAYMENT_FILL']] }
};

function call(tool, retainedScreen, { handshake = false, moved = false, old = false, native = false, spare = false, probe, settle, guest = false, args } = {}) {
  const sshRuns = [], screenRuns = [], requests = [], redemptions = [], cards = [];
  let screenLookups = 0;
  const challenge = 'd'.repeat(64);
  const answer = (runs, argv, options) => {
    runs.push({ argv, env: options.env });
    if (argv[2] === '--screen-tab' && probe) {
      options.onOutput(JSON.stringify(probe.reply), {}, { stream: 'stdout' });
      return { ok: true, value: { exitCode: probe.exitCode } };
    }
    const doc = moved && runs.length > 1 ? 'frame/later' : 'frame/doc';
    const reply = argv[2] === '--screen-tab' ? { ok: true, check: old ? 'unsupported' : CHECK,
      target: { origin: 'https://bank.example', tab: 'visit', root: doc, frames: [doc] } } : argv[2] === '--checkout-check' ?
      { ok: true, check: old ? 'unsupported' : 'foreground-checkout-v1', proof: '3'.repeat(64) } :
      { ok: true, filled: ['password'], url: SITE };
    options.onOutput(JSON.stringify(reply), {}, { stream: 'stdout' });
    return { ok: true, value: { exitCode: 0 } };
  };
  const screen = retainedScreen && { id: 'sprites:as-test-b1-c3', onScreen: async (argv, options) => answer(screenRuns, argv, options) };
  const computer = native ? { provider: 'sprites' } :
    { provider: 'ssh', ...(guest ? { sshScreen: { display: ':2', port: 6082 } } : { retainedBrowser: true }) };
  const extension = agentExtension({ digest: 'd', computer,
    tools: [{ name: tool, description: 'x', parameters: { type: 'object' } }] }, {
    invoke: async data => {
      requests.push(data);
      if (handshake && requests.length === 1) return { status: 'screenSignIn', challenge, sites: [SITE], screenCheck: CHECK };
      if (handshake && !data.screenTarget) return settle ?? { status: 'done', result: { error: 'No checked screen' }, isError: true };
      return { status: 'done', isError: false, ...(handshake ? { screenProof: challenge } : {}), ...FILLS[tool].reply };
    },
    signIn: async data => {
      redemptions.push(data);
      return { sites: [SITE], host: 'bank.example', username: 'avery', password: 'synthetic-password' };
    },
    card: async data => {
      cards.push(data);
      return { site: 'bank.example', number: 'FICTIONAL-NOT-A-CARD', exp_month: 12, exp_year: 2030 };
    },
    retainedScreen: async () => { screenLookups++; return screen; }, invokeRetries: 0, invokeRetryMs: 1 });
  const env = native || spare ? { id: 'sprites:provided', onScreen: async (argv, options) => answer(screenRuns, argv, options) } :
    { id: 'ssh:homeserver', cwd: '/srv/work/agent', exec: async (argv, options) => answer(sshRuns, argv, options) };
  args ??= tool === 'pay_by_card' ? { checkout_url: SITE } : {};
  const run = extension.tools[0].execute(args, { env, conversationId: 3, taskId: 7, callId: 'toolu_1', now: () => 0,
    snapshot: async () => ({ actorId: '1', workspaceId: '2', requests: {} }), commit: async () => {} }, {});
  return { run, sshRuns, screenRuns, requests, redemptions, cards, screenLookups: () => screenLookups };
}

for (const [tool, { commands, environment }] of Object.entries(FILLS)) {
  test(`${tool} on a retained browser runs on its Sprite as browser, never on the SSH computer`, async () => {
    const { run, sshRuns, screenRuns } = call(tool, true);
    const result = await run;
    assert.equal(result.isError, undefined, JSON.stringify(result));
    assert.deepEqual(screenRuns.map(it => it.argv), commands);
    assert.deepEqual(screenRuns.map(it => Object.keys(it.env)), environment);
    assert.deepEqual(sshRuns, []);
  });

  test(`${tool} with no screen runs nowhere`, async () => {
    const { run, sshRuns, screenRuns } = call(tool, false);
    assert.equal((await run).isError, true);
    assert.deepEqual([sshRuns, screenRuns], [[], []]);
  });
}

test('payment uses a native Sprite but never substitutes one for a missing retained screen', async () => {
  const native = call('pay_by_card', false, { native: true });
  assert.equal((await native.run).isError, undefined);
  assert.equal(native.cards.length, 1);
  assert.deepEqual(native.screenRuns.map(run => run.argv[2]), ['--checkout-check', '--checkout-check', '--checkout-fill']);
  const spare = call('pay_by_card', false, { spare: true });
  assert.equal((await spare.run).isError, true);
  assert.deepEqual([spare.screenRuns, spare.cards], [[], []]);
});

test('payment dispatch uses the exact retained screen and never substitutes one for the opted-in guest', async () => {
  const retained = call('pay_by_card', true);
  assert.equal((await retained.run).isError, undefined);
  assert.deepEqual(retained.screenRuns.map(run => run.argv[2]), ['--checkout-check', '--checkout-check', '--checkout-fill']);
  assert.deepEqual([retained.cards.length, retained.sshRuns], [1, []]);

  const guest = call('pay_by_card', true, { guest: true, spare: true });
  assert.equal((await guest.run).isError, true);
  assert.equal(guest.screenLookups(), 0, 'never resolves the separately retained Sprite');
  assert.deepEqual([guest.screenRuns, guest.sshRuns, guest.cards, guest.redemptions], [[], [], [], []]);
});

test('the real forwarder probes its retained screen, attests before requesting a secret, and rechecks before filling', async () => {
  const { run, sshRuns, screenRuns, requests, redemptions } = call('sign_in_with_saved_password', true, { handshake: true });
  assert.equal((await run).isError, undefined);
  assert.deepEqual(sshRuns, []);
  assert.deepEqual(screenRuns.map(it => it.argv[2]), ['--screen-tab', '--screen-tab', '--screen-fill']);
  assert.equal(requests[0].screenSignIn, true);
  assert.equal(requests[0].screenProof, undefined);
  assert.equal(requests[1].digest, requests[0].digest);
  assert.deepEqual(requests[1].arguments, {});
  assert.equal(requests[1].screenCheck, CHECK);
  assert.equal(redemptions[0].screenProof, requests[1].screenProof);
  assert.deepEqual(redemptions[0].screenTarget, requests[1].screenTarget);
});

test('a moved document, unsupported screen image or missing retained screen never redeems or fills', async () => {
  for (const [retained, flags] of [[true, { moved: true }], [true, { old: true }], [false, {}]]) {
    const { run, sshRuns, screenRuns, requests, redemptions } = call('sign_in_with_saved_password', retained, { handshake: true, ...flags });
    assert.equal((await run).isError, true);
    assert.equal(requests.length, 2);
    assert.equal(Boolean(requests[1].screenTarget), flags.moved === true);
    assert.deepEqual(redemptions, []);
    assert.deepEqual(sshRuns, []);
    assert.equal(screenRuns.some(it => it.argv[2] === '--screen-fill'), false);
  }
});

test('on the opted-in guest every saved fill refuses before invoking Rails, redeeming, or using another screen', async () => {
  for (const args of [{}, { step: 'security_question' }, { password_fields: ['#password'] }]) {
    const { run, screenRuns, sshRuns, requests, redemptions } = call('sign_in_with_saved_password', true,
      { handshake: true, guest: true, args });
    const result = await run;
    assert.equal(result.isError, true);
    assert.deepEqual([requests, redemptions, screenRuns, sshRuns], [[], [], [], []]);
    assert.equal(result.output[0].text, "This machine's browser-user launcher isn't set up.");
  }
});

const OLD_HELPERS = "This computer's screen helpers are older than this app: have them updated.";

test('the old fill contract on an installed screen settles the challenge without reading a password', async () => {
  const probe = { exitCode: 1, reply: { ok: false, error: 'No sign-in was given.' } };
  for (const handshake of [true, false]) {
    const { run, sshRuns, screenRuns, requests, redemptions } = call('sign_in_with_saved_password', true, { handshake, probe });
    const result = await run;
    assert.equal(result.isError, true);
    assert.equal(requests.length, handshake ? 2 : 1);
    if (handshake) assert.equal(requests[1].screenTarget, null, 'settles the original Rails challenge');
    assert.deepEqual(redemptions, []);
    assert.deepEqual(sshRuns, []);
    assert.deepEqual(screenRuns.map(it => it.argv[2]), ['--screen-tab']);
    assert.deepEqual(Object.keys(screenRuns[0].env), ['AGENT_SCREEN_ORIGINS']);
    assert.equal(result.output[0].text, OLD_HELPERS);
  }
});

test('a stale screen challenge is refused before routing a payment reply', async () => {
  const probe = { exitCode: 1, reply: { ok: false, error: 'No sign-in was given.' } };
  const settle = { status: 'done', isError: false, ...FILLS.pay_by_card.reply };
  const { run, sshRuns, screenRuns, requests, redemptions, cards, screenLookups } =
    call('sign_in_with_saved_password', true, { handshake: true, probe, settle });
  await assert.rejects(run, /invalid_rails_reply/);
  assert.equal(requests.length, 2);
  assert.equal(requests[1].screenTarget, null);
  assert.equal(screenLookups(), 1, 'never asks for a screen to pay on');
  assert.deepEqual(screenRuns.map(it => it.argv[2]), ['--screen-tab']);
  assert.deepEqual([sshRuns, redemptions, cards], [[], [], []]);
});

const NO_SCREEN = 'The screen\'s sign-in tab could not be checked, so nothing was filled. ' +
  'Open the sign-in page with visit_website and ask again. If the screen\'s image is older, ask an operator to update it.';

// The screen's own reasons, from its fill.mjs (guest/fill.mjs, --screen-tab).
const SCREEN_REASONS = [
  'Open the sign-in page with visit_website first.',
  'The sign-in tab has no page or frame on the saved HTTPS origin, so nothing was filled.',
  'The screen could not verify the saved sign-in tab, so nothing was filled.'
];

test('a sign-in whose screen check fails says the screen\'s reason, not that the screen changed', async () => {
  for (const reason of SCREEN_REASONS) {
    const { run, requests, sshRuns, screenRuns, redemptions } =
      call('sign_in_with_saved_password', true, { handshake: true, probe: { exitCode: 0, reply: { ok: false, error: reason } } });
    const result = await run;
    assert.equal(result.isError, true);
    assert.equal(result.output[0].text, reason);
    assert.equal(requests.length, 2);
    assert.equal(requests[1].screenTarget, null, 'settles the original Rails challenge');
    assert.deepEqual(screenRuns.map(it => it.argv[2]), ['--screen-tab']);
    assert.deepEqual([sshRuns, redemptions], [[], []]);
  }
});

test('each reason said is one the screen\'s fill.mjs gives', () => {
  const fill = readFileSync(new URL('../guest/fill.mjs', import.meta.url), 'utf8');
  for (const reason of SCREEN_REASONS) assert.ok(fill.includes(`'${reason}'`), reason);
});

test('a screen that did not answer, or said something else, is not reported as old helpers, and its words are not said', async () => {
  for (const probe of [
    { exitCode: 3, reply: { ok: false, error: 'No sign-in was given.' } },
    { exitCode: 1, reply: { ok: false, error: 'Other failure' } },
    { exitCode: 0, reply: { ok: false, error: 'Failed at https://bank.example/login?token=abc' } }
  ]) {
    const { run, requests, sshRuns, redemptions } = call('sign_in_with_saved_password', true, { handshake: true, probe });
    const result = await run;
    assert.equal(result.isError, true);
    assert.equal(result.output[0].text, NO_SCREEN);
    assert.equal(requests[1].screenTarget, null);
    assert.deepEqual(sshRuns, []);
    assert.deepEqual(redemptions, []);
  }
});

// A fill acts on the tab visit_website opened, so a retained browser visits there too.
test('visit_website on a retained browser opens the page on its Sprite as browser, never headless on the SSH computer', async () => {
  const { retainedVisit } = await import('../browser.mjs');
  const { retainedDesktop } = await import('../desktop.mjs');
  assert.equal(typeof retainedVisit, 'function', 'a retained browser can visit');
  const screenRuns = [], sshRuns = [];
  const screen = { id: 'sprites:as-test-b1-c3', async onScreen(argv, options) {
    screenRuns.push(argv);
    options.onOutput(JSON.stringify({ title: 'Sign in', text: 'Bank', screenshot: 'AA==' }), {}, { stream: 'stdout' });
    return { ok: true, value: { exitCode: 0 } };
  } };
  const env = { id: 'ssh:homeserver', cwd: '/srv/work/agent', exec: async argv => { sshRuns.push(argv); return { ok: false, error: { code: 'spawn_error' } }; } };
  const visit = screenFor => retainedVisit(screenFor).execute({ url: 'https://bank.example/login' }, { env }, {});
  const seen = await visit(async () => screen);
  assert.match(seen.output[0].text, /Title: Sign in/);
  assert.deepEqual(screenRuns, [['node', '/opt/agent/visit.mjs', 'https://bank.example/login']]);
  await assert.rejects(visit(async () => undefined),
    { message: "The retained screen is unavailable. Its computer could not be reached. Ask your owner to check this agent's computer in its settings." });
  await assert.rejects(visit(async () => ({ onScreen: async () => null })),
    { message: "The retained screen is unavailable. Its browser did not open the page (no screen to run it on). Ask your owner to check this agent's computer." });
  await assert.rejects(retainedDesktop(async () => ({ onDesk: async () => null })).tools[0].execute({ action: 'screenshot' }, {}, {}),
    { message: "The retained screen is unavailable. Its desktop did not answer. Ask your owner to check this agent's computer." });
  assert.deepEqual(sshRuns, []);
});
