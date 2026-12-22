import assert from 'node:assert/strict';
import test from 'node:test';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { readFileSync } from 'node:fs';
import { publicUrl, pageText, retainedVisit, visitWebsite, APPROVAL_LINKS, blocked } from '../browser.mjs';

test('only public http and https addresses are visited', () => {
  assert.equal(publicUrl('https://example.com/a?b=1'), 'https://example.com/a?b=1');
  assert.equal(publicUrl(' http://news.ycombinator.com '), 'http://news.ycombinator.com/');
  assert.equal(publicUrl('https://8.8.8.8/'), 'https://8.8.8.8/');
  // Only the approval-link path itself is refused, not a longer name that starts with it.
  assert.equal(publicUrl('https://example.com/approval_linksmith'), 'https://example.com/approval_linksmith');
  for (const bad of ['file:///etc/passwd', 'javascript:alert(1)', 'ftp://example.com', 'not a url', 'http://localhost:3000',
    'http://127.0.0.1', 'http://10.0.0.5', 'http://172.20.1.1', 'http://192.168.1.1', 'http://169.254.169.254/latest/meta-data',
    'http://100.64.0.1', 'http://[::1]/', 'http://durable_assistants-web/up', 'http://printer.local', 'http://db.internal',
    'https://user:pass@example.com',
    'https://assistants.example.test/approval_links/abc123',
    'https://assistants.example.test/approval_links/abc123/decision',
    'https://assistants.example.test/%61pproval_links/abc123',
    'https://assistants.example.test//approval_links/abc123',
    'https://assistants.example.test/Approval_Links/abc123',
    'https://assistants.example.test/approval%5Flinks/abc123%ZZ']) assert.throws(() => publicUrl(bad), Error, bad);
});

// The screen's Chromium is kept off the same path by its managed policy, on
// every hop, redirects included, as web_fetch and the browser tools are here.
test('the screen browser\'s policy blocks the approval-link path publicUrl refuses', () => {
  assert.equal(APPROVAL_LINKS, '/approval_links');
  assert.throws(() => publicUrl(`https://assistants.example.test${APPROVAL_LINKS}/abc123`), /Approval links cannot be visited/);
  const policy = JSON.parse(readFileSync(new URL('../guest/chromium-policy.json', import.meta.url), 'utf8'));
  assert.ok(policy.URLBlocklist.includes(`*${APPROVAL_LINKS}`), JSON.stringify(policy.URLBlocklist));
});

test('page text: the title, readable text without scripts or styles, entities decoded, bounded', () => {
  const html = '<html><head><title> Example &amp; Co </title><style>p{}</style></head><body><script>evil()</script>' +
    '<h1>Hello</h1><p>Fish &lt;3 chips&nbsp;today</p><div>Bye</div></body></html>';
  assert.deepEqual(pageText(html), { title: 'Example & Co', text: 'Hello\nFish <3 chips today\nBye' });
  assert.ok(pageText(`<p>${'x'.repeat(10000)}</p>`).text.length <= 6001);
});

test('the tool drives Chromium on the computer and returns what it saw: text for the model and a screenshot it can see', async () => {
  const commands = [];
  const env = {
    cwd: '/computer/7',
    createDir: async () => ({ ok: true }),
    exec: async (command, options) => {
      commands.push(command);
      if (command.includes('--dump-dom')) options.onOutput('<title>Example Domain</title><p>This domain is for examples.</p>', ctx, { stream: 'stdout' });
      return { ok: true, value: { exitCode: 0 } };
    },
    readBinaryFile: async path => (assert.equal(path, '/computer/7/.browser/screenshot.jpeg'), { ok: true, value: new Uint8Array([0xff, 0xd8, 0xff]) })
  };
  const result = await visitWebsite.execute({ url: 'https://example.com' }, { env }, ctx);
  assert.equal(commands.length, 2);
  assert.ok(commands.every(command => Array.isArray(command) && command[0] === 'chromium' && command.at(-1) === 'https://example.com/'));
  assert.ok(commands[0].includes('--screenshot=/computer/7/.browser/screenshot.jpeg'));
  assert.match(result.output[0].text, /^Visited https:\/\/example\.com\/\nTitle: Example Domain\n\nThis domain is for examples\.$/);
  assert.deepEqual(result.output[1], { type: 'image', data: Buffer.from([0xff, 0xd8, 0xff]).toString('base64'), mimeType: 'image/jpeg' });
  assert.equal(visitWebsite.replay, 'safe');
  assert.equal(visitWebsite.executionMode, 'sequential', 'visits share one tab, so they take turns');
});

test('a computer whose browser has another name still works', async () => {
  const tried = [];
  const env = {
    cwd: '/c', createDir: async () => ({ ok: true }),
    exec: async command => {
      tried.push(command[0]);
      return command[0] === 'google-chrome' ? { ok: true, value: { exitCode: 0 } } : { ok: false, error: { code: 'spawn_error', message: 'not found' } };
    },
    readBinaryFile: async () => ({ ok: true, value: new Uint8Array([1]) })
  };
  await visitWebsite.execute({ url: 'https://example.com' }, { env }, ctx);
  assert.deepEqual(tried, ['chromium', 'chromium-browser', 'google-chrome', 'google-chrome']);
});

test('without a computer, or with a private address, the tool fails plainly and never starts a browser', async () => {
  await assert.rejects(visitWebsite.execute({ url: 'https://example.com' }, { env: undefined }, ctx), /no computer/);
  let started = false;
  const env = { cwd: '/c', createDir: async () => ({ ok: true }), exec: async () => { started = true; return { ok: true, value: { exitCode: 0 } }; } };
  await assert.rejects(visitWebsite.execute({ url: 'http://169.254.169.254/' }, { env }, ctx), /Private and local/);
  assert.equal(started, false);
});

test('on a Sprite the page opens in a tab of the screen\'s browser; with no screen browser, headless Chromium instead', async () => {
  const commands = [];
  const screen = {
    id: 'sprites:ss-b1-c2', cwd: '/home/agent', createDir: async () => ({ ok: true }),
    exec: async (command, options) => {
      commands.push(command);
      options.onOutput(JSON.stringify({ title: 'Example Domain', text: 'Signed in as Maya.', screenshot: '/9j/' }) + '\n', ctx, { stream: 'stdout' });
      return { ok: true, value: { exitCode: 0 } };
    }
  };
  const seen = await visitWebsite.execute({ url: 'https://example.com' }, { env: screen }, ctx);
  assert.deepEqual(commands, [['node', '/opt/agent/visit.mjs', 'https://example.com/']]);
  assert.match(seen.output[0].text, /^Visited https:\/\/example\.com\/\nTitle: Example Domain\n\nSigned in as Maya\.$/);
  assert.deepEqual(seen.output[1], { type: 'image', data: '/9j/', mimeType: 'image/jpeg' });

  const tried = [];
  const headless = {
    id: 'sprites:ss-b1-c3', cwd: '/home/agent', createDir: async () => ({ ok: true }),
    exec: async command => { tried.push(command[0]); return { ok: true, value: { exitCode: command[0] === 'node' ? 3 : 0 } }; },
    readBinaryFile: async () => ({ ok: true, value: new Uint8Array([1]) })
  };
  await visitWebsite.execute({ url: 'https://example.com' }, { env: headless }, ctx);
  assert.deepEqual(tried, ['node', 'chromium', 'chromium']);

  // A screen that is there but failed or ran out of time is an error, never a
  // headless page the screen does not show (agent/test/same-tab.test.mjs).
  for (const ran of [{ ok: false, error: { code: 'timeout', message: 'timeout:45' } }, { ok: true, value: { exitCode: 1 } }]) {
    const started = [];
    const stuck = { ...headless, exec: async command => { started.push(command[0]); return ran; } };
    await assert.rejects(visitWebsite.execute({ url: 'https://example.com' }, { env: stuck }, ctx), /could not open https:\/\/example\.com\//);
    assert.deepEqual(started, ['node']);
  }
});

// A site that refuses automated browsers is said so, by its name, with the link for the person.
// Fixtures only, on example.com: no real site is asked.
const screenSaying = page => ({
  id: 'sprites:bl-b1-c1', cwd: '/home/agent', createDir: async () => ({ ok: true }),
  exec: async (_command, options) => {
    options.onOutput(JSON.stringify({ text: 'Reference #18.1a2b3c', screenshot: '/9j/', ...page }) + '\n', ctx, { stream: 'stdout' });
    return { ok: true, value: { exitCode: 0 } };
  }
});
const BLOCKED = (host, url) => `${host} blocks automated browsers. Give the person this link to do this step themselves: ${url}`;

test('a 403 Access Denied page is said to block automated browsers, naming the host without its port, with the link', async () => {
  const url = 'https://shop.example.com:8443/checkout?step=2';
  await assert.rejects(visitWebsite.execute({ url }, { env: screenSaying({ status: 403, title: 'Access Denied' }) }, ctx),
    { message: BLOCKED('shop.example.com', url) });
});

test('a bot check page (403, 429 or 503, with a bot check\'s title) is said to block automated browsers', async () => {
  const url = 'https://www.example.com/book';
  for (const [status, title] of [[503, 'Just a moment...'], [403, 'Attention Required! | Cloudflare'], [429, 'Verify you are human'],
    [403, 'Pardon Our Interruption']]) {
    await assert.rejects(visitWebsite.execute({ url }, { env: screenSaying({ status, title }) }, ctx),
      { message: BLOCKED('www.example.com', url) }, `${status} ${title}`);
  }
});

test('a page that answers 200, even titled Access Denied, a real 404, a 403 that is no bot check, or a page with no status is visited as before', async () => {
  for (const page of [{ status: 200, title: 'Access Denied' }, { status: 200, title: 'Example Domain' }, { status: 404, title: 'Access Denied' },
    { status: 404, title: 'Not Found' }, { status: 403, title: 'Members only' }, { title: 'Access Denied' }]) {
    const seen = await visitWebsite.execute({ url: 'https://example.com/a' }, { env: screenSaying(page) }, ctx);
    assert.match(seen.output[0].text, new RegExp(`^Visited https://example\\.com/a\nTitle: ${page.title}\n`), JSON.stringify(page));
  }
});

// The headless visit (a computer with no screen, or whose screen browser is not running) says the same block in the same
// words. Chromium's --screenshot and --dump-dom give no status, so only a page whose title is
// a bot check's has its status read, once, with curl; every other page is visited as before, with no extra request.
const headlessSaying = ({ title, status, curl = true }, commands = []) => ({
  id: 'ssh:bl-7', cwd: '/c', createDir: async () => ({ ok: true }),
  exec: async (command, options) => {
    commands.push(command);
    if (command[0] === 'curl') {
      if (!curl) return { ok: false, error: { code: 'spawn_error', message: 'curl: not found' } };
      if (status !== undefined) options.onOutput(String(status), ctx, { stream: 'stdout' });
      return { ok: true, value: { exitCode: 0 } };
    }
    if (command.includes('--dump-dom')) options.onOutput(`<title>${title}</title><p>Reference #18.1a2b3c</p>`, ctx, { stream: 'stdout' });
    return { ok: true, value: { exitCode: 0 } };
  },
  readBinaryFile: async () => ({ ok: true, value: new Uint8Array([0xff, 0xd8, 0xff]) })
});

test('headless, a 403 Access Denied page is said to block automated browsers, naming the host without its port; its status is read once', async () => {
  const url = 'https://shop.example.com:8443/checkout?step=2';
  const commands = [];
  await assert.rejects(visitWebsite.execute({ url }, { env: headlessSaying({ status: 403, title: 'Access Denied' }, commands) }, ctx),
    { message: BLOCKED('shop.example.com', url) });
  const curls = commands.filter(command => command[0] === 'curl');
  assert.equal(curls.length, 1, 'read once, never again');
  assert.deepEqual(curls[0], ['curl', '--silent', '--output', '/dev/null', '--write-out', '%{http_code}', '--max-time', '15',
    '--location', '--max-redirs', '5', '--proto', '=http,https', '--proto-redir', '=http,https', '--', url]);
});

test('headless, a bot check page (403, 429 or 503, with a bot check\'s title) is said to block automated browsers', async () => {
  const url = 'https://www.example.com/book';
  for (const [status, title] of [[503, 'Just a moment...'], [403, 'Attention Required! | Cloudflare'], [429, 'Verify you are human'],
    [403, 'Pardon Our Interruption']]) {
    await assert.rejects(visitWebsite.execute({ url }, { env: headlessSaying({ status, title }) }, ctx),
      { message: BLOCKED('www.example.com', url) }, `${status} ${title}`);
  }
});

test('headless, a 200 page, even titled Access Denied, a real 404, or a status that can\'t be read is visited as before; an ordinary title reads no status', async () => {
  for (const page of [{ status: 200, title: 'Access Denied' }, { status: 404, title: 'Access Denied' }, { status: 'garbled', title: 'Access Denied' },
    { title: 'Access Denied' }, { status: 403, title: 'Access Denied', curl: false }, { status: 403, title: 'Example Domain' }, { status: 404, title: 'Not Found' }]) {
    const commands = [];
    const seen = await visitWebsite.execute({ url: 'https://example.com/a' }, { env: headlessSaying(page, commands) }, ctx);
    assert.match(seen.output[0].text, new RegExp(`^Visited https://example\\.com/a\nTitle: ${page.title}\n`), JSON.stringify(page));
    if (page.title !== 'Access Denied') assert.ok(commands.every(command => command[0] !== 'curl'), `no status read for ${page.title}`);
  }
});

test('the screen and headless visits ask one detector, so the same page is a block on both or on neither', async () => {
  const url = 'https://shop.example.com/a';
  const pages = [[403, 'Access Denied'], [503, 'Just a moment...'], [429, 'Verify you are human'], [200, 'Access Denied'], [404, 'Access Denied'],
    [403, 'Members only'], [503, 'Example Domain']];
  for (const [status, title] of pages) {
    const said = blocked(url, { status, title });
    for (const env of [screenSaying({ status, title }), headlessSaying({ status, title })]) {
      const outcome = await visitWebsite.execute({ url }, { env }, ctx).then(() => null, error => error.message);
      assert.equal(outcome, said, `${env.id} ${status} ${title}`);
    }
  }
  assert.equal(blocked(url, { status: 403, title: 'Access Denied' }), BLOCKED('shop.example.com', url));
  assert.equal(blocked(url, { status: 200, title: 'Access Denied' }), null);
});

test('an unavailable screen visit does not go headless when its installed fill helper answers in the old protocol', async () => {
  for (const reply of [
    { exitCode: 1, output: { ok: false, error: 'No sign-in was given.' } },
    { exitCode: 0, output: { ok: false, error: 'Open the sign-in page with visit_website first.' } },
    { exitCode: 3 }
  ]) {
    const screens = [], shells = [];
    const env = {
      id: 'sprites:ss-b1-c3', cwd: '/home/agent', createDir: async () => ({ ok: true }),
      async onScreen(argv, options) {
        screens.push(argv);
        if (argv[1] === '/opt/agent/visit.mjs') return { ok: true, value: { exitCode: 3 } };
        assert.deepEqual(options.env, {}, 'the capability probe gets no credential or origin');
        if (reply.output) options.onOutput(JSON.stringify(reply.output), ctx, { stream: 'stdout' });
        return { ok: true, value: { exitCode: reply.exitCode } };
      },
      exec: async argv => { shells.push(argv[0]); return { ok: true, value: { exitCode: 0 } }; },
      readBinaryFile: async () => ({ ok: true, value: new Uint8Array([1]) })
    };
    const visit = () => visitWebsite.execute({ url: 'https://bank.example/login' }, { env }, ctx);
    if (reply.exitCode === 1) {
      await assert.rejects(visit, { message: "This computer's screen helpers are older than this app: have them updated." });
      assert.deepEqual(shells, []);
    } else {
      assert.match((await visit()).output[0].text, /^Visited https:\/\/bank\.example\/login/);
      assert.deepEqual(shells, ['chromium', 'chromium']);
    }
    assert.deepEqual(screens, [
      ['node', '/opt/agent/visit.mjs', 'https://bank.example/login'], ['node', '/opt/agent/fill.mjs', '--screen-tab']
    ]);
  }
});

test('a screen visit that fails says why, once: the guest\'s exit code or time limit and its last line of error, cut short', async () => {
  const failing = (ran, stderr = '') => ({
    id: 'sprites:ss-b1-c4', cwd: '/home/agent', createDir: async () => ({ ok: true }),
    exec: async (command, options) => { if (stderr) options.onOutput(stderr, ctx, { stream: 'stderr' }); return ran; }
  });
  const reason = 'The browser could not open https://example.com/ (Page.navigate took too long).';
  await assert.rejects(visitWebsite.execute({ url: 'https://example.com' }, { env: failing({ ok: true, value: { exitCode: 1 } }, `a warning\n${reason}\n`) }, ctx),
    error => error.message === 'The browser could not open https://example.com/ (exit 1: Page.navigate took too long)');
  const stale = 'The browser could not open https://example.com/ (the tab is on https://example.org/missing instead).';
  await assert.rejects(visitWebsite.execute({ url: 'https://example.com' }, { env: failing({ ok: true, value: { exitCode: 1 } }, `${stale}\n`) }, ctx),
    error => error.message === 'The browser could not open https://example.com/ (exit 1: the tab is on https://example.org/missing instead)' &&
      error.message.split('could not open').length === 2);
  await assert.rejects(visitWebsite.execute({ url: 'https://example.com' }, { env: failing({ ok: false, error: { code: 'timeout', message: 'timeout:55' } }) }, ctx),
    error => error.message === 'The browser could not open https://example.com/ (timed out after 55 s)');
  await assert.rejects(visitWebsite.execute({ url: 'https://example.com' }, { env: failing({ ok: true, value: { exitCode: 1 } }, `${'x'.repeat(5000)}\n`) }, ctx),
    error => error.message.length < 300 && error.message.includes('exit 1: xxx'));
});

// A retained screen (an SSH computer's kept Sprite) whose browser is not there
// yet: restarted for its guest files, or its Chromium crashed and cdp.mjs is
// starting it again. Each visit's reply is given in turn; the fill helper's
// check (sign-in.mjs) answers as a current one does.
function retainedScreen(replies) {
  const visits = [];
  const screen = { id: 'sprites:rv-b1-c1', async onScreen(argv, options) {
    if (argv[1] === '/opt/agent/fill.mjs') {
      options.onOutput(JSON.stringify({ ok: false, error: 'Open the sign-in page with visit_website first.' }), ctx, { stream: 'stdout' });
      return { ok: true, value: { exitCode: 0 } };
    }
    visits.push({ argv, waitForBrowser: options.waitForBrowser === true });
    const { ran, stderr, stdout } = replies[visits.length - 1];
    if (stderr) options.onOutput(stderr, ctx, { stream: 'stderr' });
    if (stdout) options.onOutput(stdout, ctx, { stream: 'stdout' });
    return ran;
  } };
  return { visits, visit: () => retainedVisit(async () => screen).execute({ url: 'https://shop.example.test/' }, {}, ctx) };
}
const NOT_RUNNING = { ran: { ok: true, value: { exitCode: 3 } }, stderr: "The screen's browser is not running (status 503).\n" };
const VISITED = { ran: { ok: true, value: { exitCode: 0 } }, stdout: JSON.stringify({ title: 'Shop', text: 'Basket', screenshot: '/9j/' }) + '\n' };

test('a retained visit whose browser is not up yet waits for it once, on the same screen, then visits', async () => {
  const screen = retainedScreen([NOT_RUNNING, VISITED]);
  const visited = await screen.visit();
  assert.match(visited.output[0].text, /^Visited https:\/\/shop\.example\.test\/\nTitle: Shop/);
  assert.deepEqual(screen.visits.map(each => each.waitForBrowser), [false, true], 'the second waits for DevTools first');
  assert.ok(screen.visits.every(each => each.argv[1] === '/opt/agent/visit.mjs'), 'never headless');
});

test('a retained visit whose browser never comes up fails after one wait, saying why', async () => {
  const screen = retainedScreen([NOT_RUNNING, NOT_RUNNING, VISITED]);
  await assert.rejects(screen.visit(), { message: 'The retained screen is unavailable. Its browser did not open the page ' +
    "(exit 3: The screen's browser is not running (status 503)). Ask your owner to check this agent's computer." });
  assert.equal(screen.visits.length, 2, 'once more, never a loop');
});

test('a retained visit says why its script could not run at all, and keeps no token it was told', async () => {
  const failed = retainedScreen([{ ran: { ok: false, error: { code: 'spawn_error', message: 'spawn node ENOENT' } } },
    { ran: { ok: false, error: { code: 'spawn_error', message: 'spawn node ENOENT' } } }]);
  await assert.rejects(failed.visit(), { message: /^The retained screen is unavailable\. Its browser did not open the page \(spawn_error: spawn node ENOENT\)\. Ask your owner to check this agent's computer\.$/ });
  const token = 'c'.repeat(64);
  const missing = retainedScreen([1, 2].map(() => ({ ran: { ok: true, value: { exitCode: 127 } }, stderr: `node: not found at http://127.0.0.1:9222/${token}/json/version\n` })));
  await assert.rejects(missing.visit(), error => error.message.includes('(exit 127: node: not found at http://127.0.0.1:9222/…/json/version)') && !error.message.includes(token));
});

test('a retained visit that failed on the page is not tried again', async () => {
  const screen = retainedScreen([{ ran: { ok: true, value: { exitCode: 1 } }, stderr: 'The browser could not open https://shop.example.test/ (Page.navigate took too long).\n' }, VISITED]);
  await assert.rejects(screen.visit(), { message: 'The browser could not open https://shop.example.test/ (exit 1: Page.navigate took too long)' });
  assert.equal(screen.visits.length, 1);
});
