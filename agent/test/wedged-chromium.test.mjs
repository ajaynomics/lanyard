// A screen whose Chromium is alive but does not answer DevTools: its process
// runs and holds the pipe, so it never exits for cdp.mjs to start it again.
// The browser here is a stand-in on cdp.mjs's pipe that answers as many calls
// as it is told to, then none, and stays up. visit.mjs, fill.mjs and cdp.mjs
// are the real ones; only the relay is stood in for, running each screen
// script locally as `browser` would.
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync, spawn } from 'node:child_process';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { createServer, request as httpRequest } from 'node:http';
import { join, dirname, basename } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as pause } from 'node:timers/promises';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { retainedVisit } from '../browser.mjs';
import { checkSignInScreen, fillSignIn } from '../sign-in.mjs';
import { eventually, listenCdpPort, privateDir, spawnGroup } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

const GUEST = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest');
const TOKEN = 'c'.repeat(64);
const URL_ASKED = 'https://shop.example.test/';

// Chromium on cdp.mjs's pipe (fd 3 in, fd 4 out, NUL after each message): it
// answers its first `answers` calls, then reads on and answers nothing.
const STAND_IN = `import { createReadStream, createWriteStream } from 'node:fs';
let left = Number(process.argv[2]), buffer = '';
const out = createWriteStream(null, { fd: 4 });
createReadStream(null, { fd: 3, encoding: 'utf8' }).on('data', chunk => {
  buffer += chunk;
  for (let end = buffer.indexOf('\\0'); end >= 0; end = buffer.indexOf('\\0')) {
    const { id } = JSON.parse(buffer.slice(0, end));
    buffer = buffer.slice(end + 1);
    if (left-- > 0) out.write(JSON.stringify({ id, result: { product: 'Chrome/1', protocolVersion: '1.3', userAgent: 'stand-in' } }) + '\\0');
  }
});
if (process.argv[3]) setTimeout(() => process.kill(process.pid, 'SIGKILL'), Number(process.argv[3]));
`;

// cdp.mjs on a free port, its browser the stand-in. Each start is recorded,
// and answers the number in `answers` as it is at that start. `env` sets
// cdp.mjs's own deadlines, as its arguments; `lasts`, when given, is how many ms each start lives.
async function screen(t, answers, deadlines = [], lasts = '') {
  // cdp.mjs refuses root, as a Sprite never runs it so; as root (CI), it runs as nobody.
  const root = process.getuid?.() === 0;
  const dir = root ? await mkdtemp(join(tmpdir(), 'omakase-wedged-')) : await privateDir('omakase-wedged-');
  if (root) t.after(() => rm(dir, { recursive: true, force: true }));
  const home = join(dir, 'home'), starts = join(dir, 'starts'), standIn = join(dir, 'stand-in.mjs'), chromium = join(dir, 'chromium');
  const answering = join(dir, 'answers');
  await mkdir(home);
  await writeFile(starts, '');
  await writeFile(answering, String(answers));
  await writeFile(standIn, STAND_IN);
  await writeFile(chromium, `#!/bin/sh\necho start >> '${starts}'\nexec '${process.execPath}' '${standIn}' "$(cat '${answering}')" ${lasts}\n`, { mode: 0o755 });
  if (root) execFileSync('chown', ['-R', '65534:65534', dir]);
  const cdp = spawnGroup(t, process.execPath, [join(GUEST, 'cdp.mjs'), '--port', '0', '--chromium', chromium, '--no-sandbox', ...deadlines],
    { ...(root ? { uid: 65534, gid: 65534 } : {}),
    env: { PATH: '/usr/bin:/bin', HOME: home, SPRITE_CDP_TOKEN: TOKEN, PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') },
    stdio: ['ignore', 'pipe', 'pipe']
  });
  let said = '';
  cdp.stdout.on('data', chunk => { said += chunk; });
  cdp.stderr.on('data', chunk => { said += chunk; });
  const port = await listenCdpPort(cdp);
  const started = async () => (await readFile(starts, 'utf8')).split('\n').filter(Boolean).length;
  return { home, cdp: `http://127.0.0.1:${port}/${TOKEN}`, started, said: () => said, process: cdp,
    answer: count => writeFile(answering, String(count)) };
}

// Screen scripts run here against `cdp`, as computers.mjs screenScript answers.
function onScreenFor(home, cdp, runs = []) {
  return (argv, { env = {}, onOutput } = {}) => new Promise(resolve => {
    const [, script, ...args] = argv;
    runs.push(basename(script));
    const child = spawn(process.execPath, [join(GUEST, basename(script)), ...args],
      { env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: cdp, ...env }, stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '', err = '';
    child.stdout.on('data', chunk => { out += chunk; });
    child.stderr.on('data', chunk => { err += chunk; });
    child.on('close', code => {
      if (out) onOutput?.(out, ctx, { stream: 'stdout' });
      if (err) onOutput?.(err, ctx, { stream: 'stderr' });
      resolve({ ok: true, value: { exitCode: code } });
    });
  });
}

async function visitOn(home, cdp) {
  const runs = [];
  const onScreen = onScreenFor(home, cdp, runs);
  const began = Date.now();
  const error = await retainedVisit(async () => ({ id: 'sprites:wedged', onScreen })).execute({ url: URL_ASKED }, {}, ctx).then(() => null, error => error);
  return { error, runs, seconds: (Date.now() - began) / 1000 };
}

const SIGN_IN_STEP = { screenCheck: 'exact-origin-v1', sites: ['https://shop.example.test'] };
const NOT_RUNNING = "The screen's browser did not answer. Open the sign-in page with visit_website, then ask again.";

async function checkTabOn(home, cdp) {
  await writeFile(join(home, '.visit-tab'), 'tab-1');
  return checkSignInScreen(SIGN_IN_STEP, { env: { id: 'sprites:wedged', onScreen: onScreenFor(home, cdp) } }, ctx);
}

function pageUpgrade(cdpUrl, ms = 10000) {
  return new Promise((resolve, reject) => {
    const req = httpRequest(`${cdpUrl}/devtools/page/tab-1`, {
      headers: { Connection: 'Upgrade', Upgrade: 'websocket', 'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==', 'Sec-WebSocket-Version': '13' }
    });
    const timer = setTimeout(() => { req.destroy(); reject(new Error('upgrade timed out')); }, ms);
    req.on('response', res => { clearTimeout(timer); res.resume(); resolve(res.statusCode); });
    req.on('upgrade', (_res, socket) => { clearTimeout(timer); socket.destroy(); resolve(101); });
    req.on('error', error => { clearTimeout(timer); reject(error); });
    req.end();
  });
}

const DID_NOT_ANSWER = `The browser could not open ${URL_ASKED} (exit 1: the screen's browser did not answer)`;

test('a visit to DevTools that takes the connection and never answers says the browser did not answer, at once, once', async t => {
  const home = await privateDir('omakase-wedged-home-');
  const silent = createServer(() => {});
  await new Promise(resolve => silent.listen(0, '127.0.0.1', resolve));
  t.after(() => { silent.closeAllConnections?.(); silent.close(); });
  const { error, runs, seconds } = await visitOn(home, `http://127.0.0.1:${silent.address().port}/${TOKEN}`);
  assert.equal(error?.message, DID_NOT_ANSWER);
  assert.doesNotMatch(error.message, /Try once more/);
  assert.deepEqual(runs, ['visit.mjs'], 'one visit: a browser that is there but silent is no browser still starting, nor an old helper');
  assert.ok(seconds < 15, `took ${seconds} s`);
});

test('a Chromium that answered, then stopped answering, is said so within the deadline and started again', async t => {
  const wedged = await screen(t, 1);
  await eventually(() => /the browser answered/.test(wedged.said()));

  const asked = Date.now();
  const version = await fetch(`${wedged.cdp}/json/version`, { signal: AbortSignal.timeout(10000) }).catch(error => error);
  assert.equal(version.status, 504, `${version.message ?? version.status} after ${(Date.now() - asked) / 1000} s\n${wedged.said()}`);
  assert.equal(await version.text(), 'the browser did not answer');
  assert.ok(Date.now() - asked < 5000, 'within visit.mjs\'s own 5 seconds');
  await waitFor(async () => await wedged.started() >= 2, 10000, 'wedged Chromium did not restart after /json/version 504', 10);
  assert.equal(await wedged.started(), 2, `started again, once\n${wedged.said()}`);

  // Started again, it answers once more and goes silent: the retained visit says so, and is not told to try again.
  await eventually(() => wedged.said().match(/the browser answered/g)?.length === 2, 10000);
  const { error, runs, seconds } = await visitOn(wedged.home, wedged.cdp);
  assert.equal(error?.message, DID_NOT_ANSWER);
  assert.deepEqual(runs, ['visit.mjs']);
  assert.ok(seconds < 15, `took ${seconds} s`);
});

test('a Chromium that never answers after it starts is started again, not left holding the screen', { timeout: 120000 }, async t => {
  const wedged = await screen(t, 0);
  await waitFor(async () => await wedged.started() >= 2, 60000, 'unresponsive Chromium did not restart', 10);
  assert.equal(await wedged.started(), 2, `started again, once\n${wedged.said()}`);
  assert.doesNotMatch(wedged.said(), /the browser answered/);
});

test('/json/list on a wedged Chromium returns 504 within the deadline, restarts it, and checkSignInScreen reports NOT_RUNNING with status 504', async t => {
  const wedged = await screen(t, 1);
  await eventually(() => /the browser answered/.test(wedged.said()));

  const asked = Date.now();
  const listed = await fetch(`${wedged.cdp}/json/list`, { signal: AbortSignal.timeout(10000) }).catch(error => error);
  assert.equal(listed.status, 504, `${listed.message ?? listed.status} after ${(Date.now() - asked) / 1000} s\n${wedged.said()}`);
  assert.equal(await listed.text(), 'the browser did not answer');
  assert.ok(Date.now() - asked < 5000, 'within fill.mjs\'s own 5 seconds');
  await waitFor(async () => await wedged.started() >= 2, 10000, 'wedged Chromium did not restart after /json/list 504', 10);
  assert.equal(await wedged.started(), 2, `started again, once\n${wedged.said()}`);

  await eventually(() => wedged.said().match(/the browser answered/g)?.length === 2, 10000);
  const checked = await checkTabOn(wedged.home, wedged.cdp);
  assert.equal(checked.error, `${NOT_RUNNING} It said: The browser's DevTools did not answer (status 504).`);
  await waitFor(async () => await wedged.started() >= 3, 10000, 'wedged Chromium did not restart after fill.mjs hit /json/list', 10);
  assert.equal(await wedged.started(), 3, `restarted after fill.mjs hit /json/list\n${wedged.said()}`);
});

test('PUT /json/new, /json/close and /json/activate on a wedged Chromium return 504 within the deadline and restart it', async t => {
  const wedged = await screen(t, 1);
  const endpoints = [
    ['PUT', `/json/new?${encodeURIComponent(URL_ASKED)}`],
    ['GET', '/json/close/tab-1'],
    ['GET', '/json/activate/tab-1']
  ];
  for (let i = 0; i < endpoints.length; i++) {
    const [method, path] = endpoints[i];
    await eventually(() => wedged.said().match(/the browser answered/g)?.length === i + 1, 10000);
    const asked = Date.now();
    const response = await fetch(`${wedged.cdp}${path}`, { method, signal: AbortSignal.timeout(10000) }).catch(error => error);
    assert.equal(response.status, 504, `${method} ${path}: ${response.message ?? response.status} after ${(Date.now() - asked) / 1000} s\n${wedged.said()}`);
    assert.equal(await response.text(), 'the browser did not answer');
    assert.ok(Date.now() - asked < 5000, `${method} ${path} answered within 5 s`);
    await waitFor(async () => await wedged.started() >= i + 2, 10000, `wedged Chromium did not restart after ${method} ${path} 504`, 10);
    assert.equal(await wedged.started(), i + 2, `${method} ${path} restarted Chromium\n${wedged.said()}`);
  }
});

test('WebSocket upgrade to /devtools/page (Target.attachToTarget) on a wedged Chromium returns 504 within the deadline and restarts it', async t => {
  const wedged = await screen(t, 1);
  await eventually(() => /the browser answered/.test(wedged.said()));

  const asked = Date.now();
  const status = await pageUpgrade(wedged.cdp).catch(error => error);
  assert.equal(status, 504, `${status?.message ?? status} after ${(Date.now() - asked) / 1000} s\n${wedged.said()}`);
  assert.ok(Date.now() - asked < 5000, 'answered within 5 s');
  await waitFor(async () => await wedged.started() >= 2, 10000, 'wedged Chromium did not restart after WebSocket upgrade 504', 10);
  assert.equal(await wedged.started(), 2, `started again, once\n${wedged.said()}`);
});

test('checkSignInScreen reports NOT_RUNNING with stderr on 503 and timeout, and keeps non-DevTools stderr out', async t => {
  const home = await privateDir('omakase-wedged-signin-');
  const down = createServer((_req, res) => { res.writeHead(503); res.end('the browser is not running'); });
  await new Promise(resolve => down.listen(0, '127.0.0.1', resolve));
  t.after(() => { down.closeAllConnections?.(); down.close(); });
  const on503 = await checkTabOn(home, `http://127.0.0.1:${down.address().port}/${TOKEN}`);
  assert.equal(on503.error, `${NOT_RUNNING} It said: The browser's DevTools did not answer (status 503).`);

  const silent = createServer(() => {});
  await new Promise(resolve => silent.listen(0, '127.0.0.1', resolve));
  t.after(() => { silent.closeAllConnections?.(); silent.close(); });
  const onTimeout = await checkTabOn(home, `http://127.0.0.1:${silent.address().port}/${TOKEN}`);
  assert.equal(onTimeout.error, `${NOT_RUNNING} It said: The browser's DevTools did not answer (TimeoutError).`);

  // Non-matching stderr never leaks: checkSignInScreen falls back to NO_SCREEN and fillSignIn to bare NOT_RUNNING.
  const secret = 'not-for-the-model';
  const target = { origin: 'https://shop.example.test', tab: 'tab-1', root: 'f1/r1', frames: ['f1/r1'] };
  for (const stderr of [
    `{"password":"${secret}"}\n`,
    `The browser's DevTools did not answer (x) ${secret}).\n`,
    `The browser's DevTools did not answer (status 503).\n{"password":"${secret}"}\n`
  ]) {
    const leaked = await checkSignInScreen(SIGN_IN_STEP, { env: { id: 'sprites:wedged', onScreen: async (_argv, options) => {
      options.onOutput(stderr, ctx, { stream: 'stderr' });
      return { ok: true, value: { exitCode: 3 } };
    } } }, ctx);
    assert.doesNotMatch(leaked.error, new RegExp(secret));
    assert.match(leaked.error, /sign-in tab could not be checked/);

    const filled = await fillSignIn(async () => ({ sites: SIGN_IN_STEP.sites, username: 'u', password: secret }), { callId: 'c1' }, SIGN_IN_STEP,
      { env: { id: 'sprites:wedged', onScreen: async (argv, options) => {
        if (argv[2] === '--screen-tab') {
          options.onOutput(`${JSON.stringify({ ok: true, check: 'exact-origin-v1', target })}\n`, ctx, { stream: 'stdout' });
          return { ok: true, value: { exitCode: 0 } };
        }
        options.onOutput(stderr, ctx, { stream: 'stderr' });
        return { ok: true, value: { exitCode: 3 } };
      } } }, ctx);
    assert.equal(filled.isError, true);
    assert.equal(filled.output.map(part => part.text).join(''), NOT_RUNNING);
  }
});

// A Chromium that never answers DevTools at all, as one does behind a dialog
// it shows at start (an extension it cannot read, 15 Dec 2026, which started
// again 12 times in 7 minutes and would have gone on): its start is a failed
// one however long it lasted, and after three in a row it is not started
// again. cdp.mjs says why once and stays up, as its exit would end the
// entrypoint and have the platform start the whole computer again.
const gaveUp = seconds => new RegExp(`cdp: gave up: Chromium started 3 times in a row and its DevTools never answered within ${seconds} s, so it is not started again until the computer restarts`, 'g');

test('a Chromium that never answers is started three times and then not again; cdp.mjs says why once, stays up, and DevTools says why', async t => {
  const silent = await screen(t, 0, ['--restart-ms', '50', '--start-ms', '300']);
  await waitFor(() => gaveUp('0.3').test(silent.said()), 20000, `cdp.mjs never gave up on a silent Chromium\n${silent.said()}`);
  // Time for several more starts at the waits it had reached, had it gone on.
  await pause(3000);
  assert.equal(await silent.started(), 3, silent.said());
  assert.equal(silent.said().match(gaveUp('0.3')).length, 1, `said once\n${silent.said()}`);
  assert.equal(silent.process.exitCode, null, 'cdp.mjs stays up, holding the port');
  assert.equal(silent.process.signalCode, null);
  const response = await fetch(`${silent.cdp}/json/version`, { signal: AbortSignal.timeout(5000) });
  assert.equal(response.status, 503);
  assert.equal(await response.text(), 'the browser is not running: Chromium started 3 times in a row and its DevTools never answered within 0.3 s, so it is not started again until the computer restarts');
});

test('a start that never answered resets no wait, though it lasted as long as a healthy run', async t => {
  // START_MS == HEALTHY_MS, as both were 30 s: each silent start is killed at its deadline, by then as old as a healthy run.
  const silent = await screen(t, 0, ['--restart-ms', '100', '--start-ms', '400', '--healthy-ms', '400']);
  await waitFor(() => gaveUp('0.4').test(silent.said()), 20000, `cdp.mjs never gave up on a silent Chromium\n${silent.said()}`);
  assert.match(silent.said(), /cdp: Chromium did not answer within 0\.4 s of starting \(1 of 3 times\); trying again in 0\.1 s/);
  assert.match(silent.said(), /cdp: Chromium did not answer within 0\.4 s of starting \(2 of 3 times\); trying again in 0\.2 s/);
  assert.equal(await silent.started(), 3, silent.said());
});

test('a start that answers starts the count of silent ones over', async t => {
  const screened = await screen(t, 0, ['--restart-ms', '500', '--start-ms', '1500', '--healthy-ms', '100']);
  await waitFor(() => /\(2 of 3 times\); trying again in 1\.0 s/.test(screened.said()), 20000, `no second silent start\n${screened.said()}`);
  await screened.answer(1);
  await waitFor(() => /the browser answered/.test(screened.said()), 20000, `the third start never answered\n${screened.said()}`);
  assert.equal(await screened.started(), 3);
  // Silent again: asked, it misses the deadline and is killed, and its starts from here are counted from one.
  await screened.answer(0);
  const version = await fetch(`${screened.cdp}/json/version`, { signal: AbortSignal.timeout(10000) });
  assert.equal(version.status, 504);
  await waitFor(() => gaveUp('1.5').test(screened.said()), 30000, `cdp.mjs never gave up\n${screened.said()}`);
  const after = screened.said().slice(screened.said().indexOf('the browser answered'));
  assert.match(after, /\(1 of 3 times\)/, screened.said());
  assert.equal(await screened.started(), 6, screened.said());
});

test('at the default deadlines, a run that answered and lasted 40 s is not yet a healthy one: past a silent start\'s 30 s, short of 60 s', { timeout: 90000 }, async t => {
  // Neither --start-ms nor --healthy-ms: were the healthy window back at 30 s, as long as a silent start lasts, this run would start the waits over.
  const brief = await screen(t, 1, [], 40000);
  await waitFor(async () => await brief.started() >= 2, 60000, `the 40 s run was not started again\n${brief.said()}`, 100);
  assert.match(brief.said(), /the browser answered/);
  assert.match(brief.said(), /cdp: Chromium closed soon after it started; trying again in 2\.0 s/, brief.said());
});
