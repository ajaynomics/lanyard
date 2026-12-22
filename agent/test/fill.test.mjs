// agent/guest/fill.mjs against real pages in a real Chromium over CDP: local
// https servers stand in for the sites (every name mapped to loopback, a
// throwaway self-signed certificate), and the fill runs as it does on a
// Sprite, with the sign-in in its environment alone.
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFile, execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { chmod, mkdir, readFile, writeFile } from 'node:fs/promises';
import { createServer } from 'node:https';
import { createServer as createHttpServer } from 'node:http';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { absentPort } from './absent-port.mjs';
import { listenCdpPort, privateDir, spawnGroup } from './processes.mjs';
import { navigatePage } from './real-browser.mjs';
import { waitFor } from './wait-for.mjs';

const GUEST = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest');
const CHROMIUM = [process.env.CHROME_BIN, '/usr/bin/chromium', '/usr/bin/chromium-browser', '/usr/bin/google-chrome', '/usr/bin/google-chrome-stable']
  .find(path => path && existsSync(path));
const PASSWORD = 'example-test-pass';
// fill.mjs's fillBoxes as the page runs it, from its own file, with the
// functions it is given: each from `function name(` to the brace that closes
// it at the start of a line. The no-browser tests below run it in a vm.
const FILL_SOURCE = readFileSync(join(GUEST, 'fill.mjs'), 'utf8');
const [sameSite, reachable, set, fillBoxes] = ['sameSite', 'reachable', 'set', 'fillBoxes']
  .map(name => FILL_SOURCE.match(new RegExp(`^function ${name}\\(.*?^}$`, 'ms'))?.[0]);
const FILL_BOXES = `(${fillBoxes})(${sameSite}, ${reachable}, ${set}, `;
const pause = ms => new Promise(resolve => setTimeout(resolve, ms));

const SIGN_IN = '<form><input type="text" name="user"><input type="password" name="pass"></form>';
const PAGES = {
  '/plain': SIGN_IN,
  // Cal.com's shape: a select's hidden input (Base UI's, visually hidden but with
  // client rects) between the username and the password.
  '/cal': '<form><input type="text" name="url" value="cal.com/"><input type="text" name="username">' +
    '<input type="text" id="base-ui-_r_1_-hidden-input" tabindex="-1" style="position:absolute;width:1px;height:1px;margin:-1px;' +
    'overflow:hidden;clip:rect(0 0 0 0);border:0;padding:0;white-space:nowrap">' +
    '<input type="password" name="password" autocomplete="current-password"></form>',
  // A username-first sign-in's first step, with a search box after it.
  '/username-first': '<form><input type="text" name="account" autocomplete="username"></form><input type="text" name="q" placeholder="Search">',
  '/unlabelled': '<form><input type="text"></form>',
  // Another site's sign-in in a frame, beside a search box of the page's own.
  '/outer': '<input type="text" name="q" placeholder="Search"><iframe id="signin" style="width:400px;height:200px"></iframe>',
  // A bank's: an account number besides the user ID, each named by its label.
  '/account': '<form><label for="acct">Account Number</label><input type="text" id="acct" name="acct">' +
    '<label for="uid">User ID</label><input type="text" id="uid" name="uid"><input type="password" name="pass"></form>',
  // One named only by its placeholder, after the username.
  '/customer': '<form><input type="email" name="login"><input type="text" name="cust" placeholder="Customer number"><input type="password" name="pw"></form>',
  // An account box nobody can see is no account box.
  '/hidden-account': '<form><input type="text" name="accountNumber" style="display:none"><input type="text" name="user"><input type="password" name="pass"></form>',
  // A phone provider's settings, where an API password is set: a box for it and
  // one to confirm it, beside other settings, and a hidden password box.
  '/api-password': '<form><input type="text" name="allowed_ip" value="203.0.113.7"><input type="password" id="new_password" name="new_password">' +
    '<input type="password" id="confirm_password" name="confirm_password"><input type="text" name="note">' +
    '<input type="password" name="hidden_password" style="display:none"></form>',
  '/cf': '<style>input{font:24px monospace;display:block}</style><form id=f><input id=c name=c><input type=tel id=v name=v><input id=m><input type=email id=e><textarea id=t></textarea><input id=h style=display:none><input type=number id=input_12_cc_number name="q12_productAnd[cc_number]" autocomplete=off><input type=number id=input_12_cc_ccv name="q12_productAnd[cc_ccv]" autocomplete=off><select id=input_12_cc_exp_month><option>08</option></select><select id=input_12_cc_exp_year><option>2028</option></select></form><script>ms=[];f.oninput=e=>ms.push(getComputedStyle(e.target).getPropertyValue("-webkit-text-security"));f.onsubmit=e=>{e.preventDefault();sent=Object.fromEntries(new FormData(f));};</script>',
  '/cp': '<input id=c name=c><div id=p></div><script>c.oninput=()=>p.textContent=c.value.replace(/(\\d{4})(?=\\d)/g,"$1 - ");</script>',
  '/ci': '<div id=p></div><iframe src=/cn></iframe>',
  '/cn': '<input id=c><script>c.oninput=()=>parent.p.textContent=c.value;</script>',
  '/card-delay': '<input id=c name=c><div id=p></div><script>let t;c.oninput=()=>{clearTimeout(t);p.textContent="";if(c.value)t=setTimeout(()=>p.textContent=c.value,300);};</script>',
  '/card-blur': '<input id=c name=c><div id=p></div><script>c.onblur=()=>p.textContent=c.value;c.oninput=()=>{if(!c.value)p.textContent="";};</script>',
  '/card-price': '<form><input id=c name=c><input type=tel id=v name=v></form><p>Total: $123.00 Ref 91234560</p>',
  '/card-token': '<form><input id=c name=c></form><p>Code: 123456.</p>',
  // A page that strips a box's dots, and pages that copy its value into another box.
  '/strip-dots': '<style>input{font:24px monospace}</style><input id=c name=c><script>c.oninput=()=>setTimeout(()=>c.style.removeProperty("-webkit-text-security"),50);</script>',
  '/copy-box': '<input id=c name=c><input id=m name=m><script>c.oninput=()=>m.value=c.value;</script>',
  '/copy-pw': '<input id=c name=c><input type=password id=m name=m><script>c.oninput=()=>m.value=c.value;</script>',
  // A paged form (Jotform's shape): the card box is in a section not yet shown.
  '/paged': '<form><section id=p5><button type=button id=next onclick="p5.hidden=true;p6.style.display=\'block\'">Next</button></section>' +
    '<section id=p6 style=display:none><input type=number id=input_12_cc_number name=cc autocomplete=off></section></form>',
  '/card-exp': '<input id=c name=c><div id=p></div><script>c.oninput=()=>p.textContent=c.value?c.value.replace(/(\\d{4})(?=\\d)/g,"$1 ")+" 12/28":"";</script>',
  // A login form that enables its button only on typed input: the browser's
  // own input events, never a script's. Each box already holds something, as
  // a box the browser or an earlier try filled does.
  '/typed-only': '<form><input type="email" name="user" value="someone-else@example.net"><input type="password" name="pass" value="stale-password">' +
    '<button disabled>Sign in</button></form><script>window.seen = []; const typed = new Set(); const form = document.forms[0];' +
    'for (const type of ["input", "change"]) form.addEventListener(type, event => { seen.push(`${type} ${event.target.name} ${event.isTrusted}`);' +
    'if (type === "input" && event.isTrusted) typed.add(event.target.name); form.querySelector("button").disabled = typed.size < 2; });</script>',
  // Another site's page around a sign-in frame that keeps taking the focus
  // back to its own box.
  // A vault's sign-in page: an email box of its own, under the vault extension's
  // full-screen frame (made-up hosts only).
  '/vault-login': '<form><input type="email" name="username" autocomplete="username"></form>' +
    '<iframe id="signin" style="position:fixed;top:0;left:0;width:100%;height:100%;border:0"></iframe>',
  '/vault-plain': '<form><input type="email" name="username" autocomplete="username"></form>',
  // A username box, and ten sandboxed frames, whose opaque origins no fill checks.
  '/many-frames': '<form><input type="email" name="username" autocomplete="username"></form>' + '<iframe sandbox srcdoc="<p>a frame</p>"></iframe>'.repeat(10),
  '/grabby': '<input type="text" name="q"><iframe id="signin" style="width:400px;height:200px"></iframe>' +
    '<script>setInterval(() => document.querySelector("[name=q]").focus(), 0);</script>'
};

// A password box a person can't see or use, before the real one: never the one filled.
const DECOYS = {
  'aria-hidden': '<div aria-hidden="true"><input type="password" name="decoy"></div>',
  inert: '<div inert><input type="password" name="decoy"></div>',
  'off the left': '<input type="password" name="decoy" style="position:absolute;left:-9999px">',
  'off the top': '<input type="password" name="decoy" style="position:absolute;top:-9999px">',
  clip: '<input type="password" name="decoy" style="position:absolute;clip:rect(0 0 0 0)">',
  'clip-path': '<input type="password" name="decoy" style="clip-path:inset(50%)">',
  disabled: '<input type="password" name="decoy" disabled>',
  'read-only': '<input type="password" name="decoy" readonly>'
};
for (const [name, decoy] of Object.entries(DECOYS))
  PAGES[`/decoy-${name.replaceAll(' ', '-')}`] = `<form><input type="text" name="user">${decoy}<input type="password" name="pass"></form>`;

async function waitForDevTools(profile) {
  const deadline = performance.now() + 10_000;
  const portFile = join(profile, 'DevToolsActivePort');
  while (performance.now() < deadline) {
    const address = await readFile(portFile, 'utf8').catch(error => {
      if (error.code !== 'ENOENT') throw error;
      return '';
    });
    const port = address.match(/^(\d+)\n/)?.[1];
    const remaining = Math.floor(deadline - performance.now());
    if (remaining <= 0) break;
    if (port) {
      const cdp = `http://127.0.0.1:${port}`;
      const version = await fetch(`${cdp}/json/version`, { signal: AbortSignal.timeout(remaining) })
        .then(response => response.ok ? response.json() : null)
        .catch(error => {
          const code = error.code ?? error.cause?.code;
          if (code === 'ECONNREFUSED' || code === 'ECONNRESET' || error.name === 'TimeoutError' || error.name === 'AbortError') return null;
          throw error;
        });
      if (version?.webSocketDebuggerUrl) return cdp;
    }
    await pause(Math.min(50, Math.max(0, deadline - performance.now())));
  }
  assert.fail('Chromium DevTools did not answer /json/version');
}

// A Chromium with one tab, https sites on loopback (every name), plain http at
// plain.example.net, and the fill run as the Sprite runs it.
async function browser(t, { extensions = [], throughPipe = false } = {}) {
  assert.ok(CHROMIUM, 'these tests need Chromium (set CHROME_BIN)');
  const dir = await privateDir('omakase-fill-');
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', join(dir, 'key.pem'), '-out', join(dir, 'cert.pem'),
    '-days', '1', '-subj', '/CN=example.com'], { stdio: 'ignore' });
  const serve = (request, response) => {
    const url = new URL(request.url, 'https://x');
    response.setHeader('content-type', 'text/html');
    let body = PAGES[url.pathname] ?? '';
    if (['/outer', '/grabby', '/vault-login'].includes(url.pathname)) body = body.replace('<iframe id="signin"', `<iframe id="signin" src="${url.searchParams.get('frame')}"`);
    response.end(`<title>${request.headers.host.split(':')[0]} ${url.pathname}</title>${body}`);
  };
  const site = createServer({ key: await readFile(join(dir, 'key.pem')), cert: await readFile(join(dir, 'cert.pem')) }, serve);
  const plain = createHttpServer(serve);
  await new Promise(resolve => site.listen(0, '127.0.0.1', resolve));
  await new Promise(resolve => plain.listen(0, '127.0.0.1', resolve));
  const port = site.address().port;
  const profile = join(dir, 'profile');
  const flags = ['--headless=new', '--no-sandbox', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
    // Chrome (CI's) upgrades plain http to https first; the http case needs it plain.
    // A test that loads an extension also needs Chrome's own switch for it back on.
    `--disable-features=HttpsUpgrades,HttpsFirstBalancedModeAutoEnable${extensions.length ? ',DisableLoadExtensionCommandLineSwitch' : ''}`,
    ...(extensions.length ? [`--load-extension=${extensions.join(',')}`, `--disable-extensions-except=${extensions.join(',')}`] : []),
    `--user-data-dir=${profile}`, '--remote-debugging-address=127.0.0.1', '--remote-debugging-port=0', '--ignore-certificate-errors',
    `--host-resolver-rules=MAP plain.example.net 127.0.0.1:${plain.address().port}, MAP * 127.0.0.1:${port}`, 'about:blank'];
  let cdp;
  if (!throughPipe) spawnGroup(t, CHROMIUM, flags, { stdio: 'ignore' });
  else cdp = await piped(t, dir, flags);
  t.after(() => { for (const server of [site, plain]) { server.closeAllConnections?.(); server.close(); } });
  if (!throughPipe) cdp = await waitForDevTools(profile);
  const home = join(dir, 'home');
  await mkdir(home);

  const targets = async () => (await (await fetch(`${cdp}/json/list`)).json());
  const pages = async () => (await targets()).filter(tab => tab.type === 'page');
  // DevTools can answer before Chrome lists its first tab, which a loaded
  // runner shows (CI runs 10748, 10750): wait for the tab, not for a clock.
  await waitFor(async () => (await pages()).length > 0, 10000, 'chrome page tab not up');
  const call = async (target, method, params = {}) => {
    const socket = new WebSocket(target.webSocketDebuggerUrl);
    await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
    try {
      socket.send(JSON.stringify({ id: 1, method, params }));
      const reply = await waitFor(
        new Promise(resolve => { socket.onmessage = event => { const message = JSON.parse(event.data); if (message.id === 1) resolve(message); }; }),
        5000,
        `CDP ${method} did not reply`
      );
      return reply.result;
    } finally {
      socket.close();
    }
  };
  // Each input's name (or id) and value, in the page or frame on `url`.
  const values = async url => {
    const target = (await targets()).find(each => each.url.startsWith(url));
    assert.ok(target, `a page or frame on ${url}`);
    const read = await call(target, 'Runtime.evaluate', { returnByValue: true,
      expression: 'Object.fromEntries([...document.querySelectorAll("input")].map(field => [field.name || field.id || field.type, field.value]))' });
    return read.result.value;
  };
  // visit_website's own script, so the page is in the tab ~/.visit-tab names.
  const visit = url => new Promise(resolve => execFile(process.execPath, [join(GUEST, 'visit.mjs'), url.replace('PORT', port)],
    { env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: cdp } }, (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout, stderr })));
  const open = async url => {
    const visited = await visit(url);
    assert.equal(visited.code, 0, visited.stderr);
  };
  const fill = signIn => new Promise(resolve => execFile(process.execPath, [join(GUEST, 'fill.mjs')],
    { env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: cdp, AGENT_SIGN_IN: JSON.stringify({ username: 'maya', password: PASSWORD, ...signIn }) } },
    (error, stdout, stderr) => {
      assert.equal(stdout.includes(PASSWORD) || stderr.includes(PASSWORD), false, 'the password is never printed');
      if (signIn.account) assert.equal(stdout.includes(signIn.account) || stderr.includes(signIn.account), false, 'nor the account');
      let reply = null;
      try { reply = JSON.parse(stdout); } catch (parseError) { if (!(parseError instanceof SyntaxError)) throw parseError; }
      resolve({ code: error?.code ?? 0, reply, stderr });
    }));
  // The saved screen sign-in, as the sidecar runs it: --screen-tab with the saved origins, then
  // --screen-fill with the target it checked and the sign-in.
  // `more`: more of the fill's environment, as NODE_OPTIONS.
  const screen = (argv, env) => new Promise(resolve => execFile(process.execPath, [join(GUEST, 'fill.mjs'), argv],
    { env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: cdp, ...env } }, (error, stdout, stderr) => resolve({ stdout, stderr })));
  const screenFill = async (origin, signIn, more = {}) => {
    const probe = await screen('--screen-tab', { AGENT_SCREEN_ORIGINS: JSON.stringify([origin]), ...more });
    const checked = JSON.parse(probe.stdout);
    const filled = checked.ok ? await screen('--screen-fill', { AGENT_SCREEN_SIGN_IN: JSON.stringify({ target: checked.target, signIn }), ...more }) : { stdout: '', stderr: '' };
    return { checked, reply: filled.stdout ? JSON.parse(filled.stdout) : null, said: [probe.stdout, probe.stderr, filled.stdout, filled.stderr].join('') };
  };
  return { port, cdp, pages, targets, call, values, open, visit, fill, screenFill, url: path => `https://${path.replace('PORT', port)}` };
}

test('the sign-in goes to the tab visit_website opened, never to the person\'s tab in front or another window\'s, though each is a sign-in on the site', async t => {
  const chrome = await browser(t);
  const none = await chrome.fill({ host: 'example.com' });
  assert.equal(none.code, 0);
  assert.deepEqual(none.reply, { ok: false, error: 'Open the sign-in page with visit_website first.' });

  const [person] = await chrome.pages();
  await navigatePage(person, chrome.url('person.example.com:PORT/plain'));
  await chrome.open('https://app.example.com:PORT/plain');
  const version = await (await fetch(`${chrome.cdp}/json/version`)).json();
  const { targetId } = await chrome.call(version, 'Target.createTarget', { url: 'about:blank', newWindow: true });
  const other = (await chrome.pages()).find(tab => tab.id === targetId);
  assert.ok(other, 'new window tab is listed');
  await navigatePage(other, chrome.url('other.example.com:PORT/plain'));

  const result = await chrome.fill({ host: 'example.com' });
  assert.equal(result.code, 0);
  assert.deepEqual(result.reply, { ok: true, filled: ['username', 'password'], url: chrome.url('app.example.com:PORT/plain') });
  assert.deepEqual(await chrome.values(chrome.url('app.example.com:PORT/plain')), { user: 'maya', pass: PASSWORD });
  assert.deepEqual(await chrome.values(chrome.url('person.example.com:PORT/plain')), { user: '', pass: '' });
  assert.deepEqual(await chrome.values(chrome.url('other.example.com:PORT/plain')), { user: '', pass: '' });
});

test('Cal.com\'s shape: the username and password are filled, never the select\'s hidden input between them', async t => {
  const chrome = await browser(t);
  await chrome.open('https://app.example.com:PORT/cal?next=%2F#top');
  const result = await chrome.fill({ host: 'example.com' });
  assert.equal(result.code, 0);
  assert.deepEqual(result.reply, { ok: true, filled: ['username', 'password'], url: chrome.url('app.example.com:PORT/cal') });
  assert.deepEqual(await chrome.values(chrome.url('app.example.com:PORT/cal')),
    { url: 'cal.com/', username: 'maya', 'base-ui-_r_1_-hidden-input': '', password: PASSWORD });
});

test('a password box hidden, inert, off the page, clipped away, disabled or read-only is never filled; the visible one after it is', async t => {
  const chrome = await browser(t);
  for (const name of Object.keys(DECOYS)) {
    const path = `/decoy-${name.replaceAll(' ', '-')}`, page = chrome.url(`app.example.com:PORT${path}`);
    await chrome.open(`https://app.example.com:PORT${path}`);
    const result = await chrome.fill({ host: 'example.com' });
    assert.equal(result.code, 0, `${name}: ${result.stderr}`);
    assert.deepEqual(result.reply, { ok: true, filled: ['username', 'password'], url: page }, name);
    assert.deepEqual(await chrome.values(page), { user: 'maya', decoy: '', pass: PASSWORD }, name);
  }
});

test('no password field: a field marked for the username is filled; a page with only an unlabelled text box is refused', async t => {
  const chrome = await browser(t);
  await chrome.open('https://accounts.example.com:PORT/username-first');
  const first = await chrome.fill({ host: 'example.com' });
  assert.equal(first.code, 0);
  assert.deepEqual(first.reply, { ok: true, filled: ['username'], url: chrome.url('accounts.example.com:PORT/username-first') });
  assert.deepEqual(await chrome.values(chrome.url('accounts.example.com:PORT/username-first')), { account: 'maya', q: '' });

  await chrome.open('https://accounts.example.com:PORT/unlabelled');
  const unlabelled = await chrome.fill({ host: 'example.com' });
  assert.equal(unlabelled.code, 0);
  assert.equal(unlabelled.reply.ok, false);
  assert.match(unlabelled.reply.error, /no password field/i);
  assert.deepEqual(await chrome.values(chrome.url('accounts.example.com:PORT/unlabelled')), { text: '' });
});

const compactFrameTree = tree => tree?.frame ? ({
  id: tree.frame.id,
  parentId: tree.frame.parentId,
  url: tree.frame.url,
  loaderId: tree.frame.loaderId,
  ...(tree.childFrames?.length ? { childFrames: tree.childFrames.map(compactFrameTree) } : {})
}) : null;

test('a sign-in in a frame from another site is filled when the frame is on the sign-in\'s site, never when only the page is', async t => {
  const started = performance.now();
  const timings = [];
  const mark = (step, extra) => timings.push({ step, ms: Math.round(performance.now() - started), ...(extra ? { extra } : {}) });
  let chrome, inFrame, onlyPage;
  try {
    mark('browser:start');
    chrome = await browser(t);
    mark('browser:ready', { port: chrome.port });
    const frame = chrome.url('idmsa.example.com:PORT/plain');

    mark('open:1:start');
    await chrome.open(`https://www.example.org:PORT/outer?frame=${encodeURIComponent(frame)}`);
    mark('open:1:done');
    const targets = await chrome.targets();
    mark('targets:1', { count: targets.length });
    assert.ok(targets.some(each => each.type === 'iframe' && each.url === frame), 'the frame runs in its own process');

    mark('fill:1:start');
    inFrame = await chrome.fill({ host: 'idmsa.example.com' });
    mark('fill:1:done', { code: inFrame.code, ok: inFrame.reply?.ok });
    assert.equal(inFrame.code, 0, inFrame.stderr);
    assert.deepEqual(inFrame.reply, { ok: true, filled: ['username', 'password'], url: frame });
    assert.deepEqual(await chrome.values(frame), { user: 'maya', pass: PASSWORD });
    assert.deepEqual(await chrome.values(chrome.url('www.example.org:PORT/outer')), { q: '' });
    mark('values:1:done');

    mark('open:2:start');
    await chrome.open(`https://www.example.org:PORT/outer?frame=${encodeURIComponent(frame)}`);
    mark('open:2:done');
    mark('fill:2:start');
    onlyPage = await chrome.fill({ host: 'www.example.org' });
    mark('fill:2:done', { code: onlyPage.code, ok: onlyPage.reply?.ok });
    assert.equal(onlyPage.code, 0, onlyPage.stderr);
    assert.equal(onlyPage.reply.ok, false);
    assert.match(onlyPage.reply.error, /no password field/i);
    assert.deepEqual(await chrome.values(frame), { user: '', pass: '' });
    assert.deepEqual(await chrome.values(chrome.url('www.example.org:PORT/outer')), { q: '' });
    mark('values:2:done');
  } catch (error) {
    mark('failed', { message: error?.message });
    let targetSummary = null, frameTrees = null;
    if (chrome) {
      const listed = await chrome.targets().catch(() => null);
      targetSummary = listed?.map(({ id, type, url, parentId }) => ({ id, type, url, parentId })) ?? null;
      if (listed) {
        frameTrees = await Promise.all(listed.filter(each => ['page', 'iframe'].includes(each.type)).map(async target => ({
          targetId: target.id,
          type: target.type,
          url: target.url,
          frameTree: compactFrameTree((await chrome.call(target, 'Page.getFrameTree').catch(() => null))?.frameTree)
        })));
      }
    }
    const detail = JSON.stringify({
      timings,
      targets: targetSummary,
      frameTrees,
      inFrame: inFrame ? { code: inFrame.code, reply: inFrame.reply, stderr: inFrame.stderr } : null,
      onlyPage: onlyPage ? { code: onlyPage.code, reply: onlyPage.reply, stderr: onlyPage.stderr } : null
    });
    process.stderr.write(`fill.test cross-site frame failure diagnostics: ${detail}\n`);
    throw error;
  }
});

// Set by script with the page's own events, the values were there but the
// button stayed disabled: the page counts only input the browser trusts.
test('a form that enables its button only on typed input is enabled, the old text in each box replaced, and the focus left on the password', async t => {
  const chrome = await browser(t);
  const page = chrome.url('app.example.com:PORT/typed-only');
  await chrome.open('https://app.example.com:PORT/typed-only');
  const result = await chrome.fill({ host: 'example.com' });
  assert.equal(result.code, 0, result.stderr);
  assert.deepEqual(result.reply, { ok: true, filled: ['username', 'password'], url: page });
  assert.deepEqual(await chrome.values(page), { user: 'maya', pass: PASSWORD });
  const tab = (await chrome.targets()).find(each => each.url === page);
  const read = async expression => (await chrome.call(tab, 'Runtime.evaluate', { returnByValue: true, expression })).result.value;
  assert.equal(await read('document.querySelector("button").disabled'), false, 'the button is enabled');
  // The focus stays on the password box, so the act helper reads and types nothing there, and its submit sends this form.
  assert.equal(await read('document.activeElement.name'), 'pass');
  // The username's change is the browser's, as the focus moved on; the password's is the fill's own, as before.
  assert.deepEqual(await read('seen'), ['input user true', 'change user true', 'input pass true', 'change pass false']);
});

// The browser types into whatever has the focus, so a box is typed into only
// while it has it. The page around another site's frame cannot take the text.
test('a page that takes the focus back from a sign-in frame being typed into never gets the text', async t => {
  const chrome = await browser(t);
  const frame = chrome.url('signin.example.com:PORT/plain');
  await chrome.open(`https://www.example.org:PORT/grabby?frame=${encodeURIComponent(frame)}`);
  const result = await chrome.fill({ host: 'signin.example.com' });
  assert.equal(result.code, 0, result.stderr);
  assert.deepEqual(await chrome.values(chrome.url('www.example.org:PORT/grabby')), { q: '' });
  // Whether the page took the focus between two boxes is a race; either way the text went only into the frame.
  if (result.reply.ok) assert.deepEqual(await chrome.values(frame), { user: 'maya', pass: PASSWORD });
  else {
    assert.equal(result.reply.error, 'The page changed while filling, so filling stopped part way. Look at the page before sending it.');
    const { user, pass } = await chrome.values(frame);
    assert.ok(['', 'maya'].includes(user) && ['', PASSWORD].includes(pass));
  }
});

test('nothing is filled on another site, a look-alike, or over http, and the refusal names the tab it saw', async t => {
  const chrome = await browser(t);
  for (const url of ['https://bank.example.com.evil.test:PORT/plain', 'https://evilbank.example.com:PORT/plain', 'http://plain.example.net/plain']) {
    await chrome.open(url);
    const result = await chrome.fill({ host: url.startsWith('http:') ? 'plain.example.net' : 'bank.example.com' });
    assert.equal(result.code, 0, url);
    assert.equal(result.reply.ok, false, url);
    assert.match(result.reply.error, /^The tab visit_website last opened, ".+", is on https?:\/\/[a-z.]+, not on [a-z.]+ over https, so nothing was filled\.$/, url);
    assert.deepEqual(Object.values(await chrome.values(url.replace('PORT', chrome.port))), ['', ''], url);
  }
});

test('a saved account goes into the page\'s account box, the username into the user ID box, and the password into its own', async t => {
  const chrome = await browser(t);
  await chrome.open('https://bank.example.com:PORT/account');
  const result = await chrome.fill({ host: 'example.com', account: '12345' });
  assert.equal(result.code, 0);
  assert.deepEqual(result.reply, { ok: true, filled: ['account', 'username', 'password'], url: chrome.url('bank.example.com:PORT/account') });
  assert.deepEqual(await chrome.values(chrome.url('bank.example.com:PORT/account')), { acct: '12345', uid: 'maya', pass: PASSWORD });

  await chrome.open('https://bank.example.com:PORT/customer');
  const customer = await chrome.fill({ host: 'example.com', account: '12345' });
  assert.deepEqual(customer.reply.filled, ['account', 'username', 'password']);
  assert.deepEqual(await chrome.values(chrome.url('bank.example.com:PORT/customer')), { login: 'maya', cust: '12345', pw: PASSWORD });
});

test('a page with no account box is filled as before, and says the saved account was not needed', async t => {
  const chrome = await browser(t);
  for (const path of ['/plain', '/hidden-account']) {
    await chrome.open(`https://bank.example.com:PORT${path}`);
    const result = await chrome.fill({ host: 'example.com', account: '12345' });
    assert.equal(result.code, 0, path);
    assert.deepEqual(result.reply, { ok: true, filled: ['username', 'password'], url: chrome.url(`bank.example.com:PORT${path}`), accountUnused: true }, path);
    assert.equal(Object.values(await chrome.values(chrome.url(`bank.example.com:PORT${path}`))).includes('12345'), false, path);
  }
  await chrome.open('https://bank.example.com:PORT/hidden-account');
  const without = await chrome.fill({ host: 'example.com' });
  assert.deepEqual(without.reply.filled, ['username', 'password'], 'a hidden account box asks for nothing');
});

test('a page that asks for an account the saved sign-in lacks is not filled at all, and says so', async t => {
  const chrome = await browser(t);
  await chrome.open('https://bank.example.com:PORT/account');
  const result = await chrome.fill({ host: 'example.com' });
  assert.equal(result.code, 0);
  assert.equal(result.reply.ok, false);
  assert.match(result.reply.error, /^Nothing was filled: the page also asks for an account number/);
  assert.match(result.reply.error, /ask the person/i);
  assert.deepEqual(await chrome.values(chrome.url('bank.example.com:PORT/account')), { acct: '', uid: '', pass: '' });
});

// A real entry's "Account:" line held a note of a hundred characters, which was
// typed into a firm's account box. An account number has no spaces and is short.
test('an Account line that reads like a note is not typed, and the agent is told why', async t => {
  const chrome = await browser(t);
  await chrome.open('https://bank.example.com:PORT/account');
  const note = 'QZ7FIRM is the firm code but call the office first, the portal locks after two failed tries this month';
  const result = await chrome.fill({ host: 'example.com', account: note });
  assert.equal(result.code, 0);
  assert.equal(result.reply.ok, false);
  assert.match(result.reply.error, /^Nothing was filled: the saved sign-in's "Account:" line does not look like an account number/);
  assert.equal(result.reply.error.includes('QZ7FIRM'), false, 'the account is never echoed');
  assert.deepEqual(await chrome.values(chrome.url('bank.example.com:PORT/account')), { acct: '', uid: '', pass: '' });

  for (const odd of ['QZ7 FIRM', 'Q'.repeat(41)]) {
    const refused = await chrome.fill({ host: 'example.com', account: odd });
    assert.equal(refused.reply.ok, false, odd);
  }

  const code = await chrome.fill({ host: 'example.com', account: 'QZ7FIRM1' });
  assert.deepEqual(code.reply.filled, ['account', 'username', 'password']);
  assert.deepEqual(await chrome.values(chrome.url('bank.example.com:PORT/account')), { acct: 'QZ7FIRM1', uid: 'maya', pass: PASSWORD });
});

// The real case: setting an API password from a saved entry, where the site
// saves nothing until the Confirm Password box matches the New Password box.
test('named password boxes, a confirm box among them, get the password and nothing else is touched', async t => {
  const chrome = await browser(t);
  const page = chrome.url('phone.example.com:PORT/api-password');
  const before = { allowed_ip: '203.0.113.7', new_password: '', confirm_password: '', note: '', hidden_password: '' };
  await chrome.open('https://phone.example.com:PORT/api-password');
  const result = await chrome.fill({ host: 'example.com', password: undefined, username: undefined,
    boxes: { selectors: ['#new_password', 'input[name=confirm_password]'], password: PASSWORD } });
  assert.equal(result.code, 0, result.stderr);
  assert.deepEqual(result.reply, { ok: true, filled: ['password box #new_password', 'password box input[name=confirm_password]'], url: page });
  assert.deepEqual(await chrome.values(page), { ...before, new_password: PASSWORD, confirm_password: PASSWORD });
});

test('each named box the fill refuses says why: not there, not a CSS selector, the wrong type, locked or hidden (no browser)', async () => {
  const { runInNewContext: R } = await import('node:vm');
  const box = (more = {}) => ({ tagName: 'INPUT', type: 'number', closest: () => 0, checkVisibility: () => 1,
    getBoundingClientRect: () => ({ width: 9, height: 9, right: 9, bottom: 9 }), ...more });
  const page = { '#card': box(), '#hidden': box({ checkVisibility: () => 0 }), '#off': box({ disabled: true }), '#mail': box({ type: 'email' }),
    '#pick': box({ tagName: 'SELECT', type: 'select-one' }), '#fixed': box({ readOnly: true }), '#div': box({ tagName: 'DIV', type: 'text' }) };
  const run = selectors => JSON.parse(JSON.stringify(R(`${FILL_BOXES}"form.example.test",${JSON.stringify(selectors)},null)`, { location: new URL('https://form.example.test/'),
    document: { querySelector: s => { if (s === '###') throw new Error('bad'); return page[s] ?? null; } },
    getComputedStyle: () => ({ clip: '', clipPath: '' }), scrollX: 0, scrollY: 0 })));
  assert.deepEqual(run(['#card', '#hidden', '#off', '#mail', '#pick', '#nowhere', '###']), { origin: 'https://form.example.test',
    refused: [['#hidden', 'hidden'], ['#off', 'locked'], ['#mail', 'type'], ['#pick', 'type'], ['#nowhere', 'missing'], ['###', 'invalid']] });
  assert.deepEqual(run(['#card']).filled, ['password box #card']);
  assert.deepEqual(run(['#fixed', '#div']).refused, [['#fixed', 'locked'], ['#div', 'type']]);
});

// A stand-in browser: the page, a frame on its origin and one elsewhere.
test('a screen fill\'s refusal lists each frame on the site and counts frames elsewhere (no browser)', async t => {
  const home = await privateDir('omakase-fill-frames-');
  const { WebSocketServer } = await import('ws');
  await writeFile(join(home, '.visit-tab'), 'tab1');
  await writeFile(join(home, '.visit-sign-in-tab'), 'tab1');
  const SITE = 'https://signin.example.test', frames = { 'root-1': SITE + '/pay', 'same-1': SITE + '/card', 'other-1': 'https://pay.elsewhere.test/' };
  const boxes = { u1: [['#card', 'missing'], ['#cvc', 'type']], u2: [['#cvc', 'locked']] };
  let port;
  const server = createHttpServer((request, response) => request.url === '/json/list'
    ? response.end(JSON.stringify([{ id: 'tab1', type: 'page', url: frames['root-1'], webSocketDebuggerUrl: `ws://127.0.0.1:${port}/devtools/page/tab1` }]))
    : response.writeHead(404).end());
  const sockets = new WebSocketServer({ server });
  sockets.on('connection', socket => socket.on('message', raw => {
    const { id, method, params } = JSON.parse(raw), send = result => socket.send(JSON.stringify({ id, result }));
    if (method === 'Page.getFrameTree') return send({ frameTree: { frame: { id: 'root-1', loaderId: 'l1', url: frames['root-1'] },
      childFrames: ['same-1', 'other-1'].map(f => ({ frame: { id: f, loaderId: 'l1', url: frames[f] } })) } });
    if (method === 'Page.createIsolatedWorld') {
      const n = Object.keys(frames).indexOf(params.frameId) + 1;
      socket.send(JSON.stringify({ method: 'Runtime.executionContextCreated', params: { context: { id: n, name: 'agent-fill', uniqueId: `u${n}`, auxData: { frameId: params.frameId } } } }));
      return send({ executionContextId: n });
    }
    if (method === 'Runtime.evaluate') {
      const world = params.uniqueContextId ?? `u${params.contextId}`, own = world !== 'u3';
      const value = params.expression.includes('function fillBoxes') ? own ? { origin: SITE, refused: boxes[world] } : null :
        params.expression.includes('sites.find') && own ? SITE : null;
      return send({ result: { value } });
    }
    send({});
  }));
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  port = server.address().port;
  t.after(() => new Promise(resolve => { sockets.close(); server.close(resolve); server.closeAllConnections?.(); }));
  const boxed = { selectors: ['#card', '#cvc'], password: '4111111111111111' };
  for (const [argv, env] of [[['--screen-fill'], { AGENT_SCREEN_SIGN_IN: JSON.stringify({ signIn: { boxes: boxed },
    target: { tab: 'tab1', origin: SITE, root: 'root-1/l1', frames: ['root-1/l1', 'same-1/l1'] } }) }],
  [[], { AGENT_SIGN_IN: JSON.stringify({ host: 'signin.example.test', boxes: boxed }) }]]) {
    const result = await new Promise(resolve => execFile(process.execPath, [join(GUEST, 'fill.mjs'), ...argv],
      { env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: `http://127.0.0.1:${port}`, ...env } }, (error, stdout, stderr) => resolve({ stdout, stderr })));
    assert.deepEqual(JSON.parse(result.stdout), { ok: false, error: ['Nothing was filled.',
      `- frame 1 of 2, ${SITE}: #card is in another frame; #cvc is not a password, text, phone or number box`,
      `- frame 2 of 2, ${SITE}: #cvc is disabled or read-only`,
      '- 1 frame on other sites, which are never filled'].join('\n') }, `${argv}: ${result.stderr}`);
  }
});

test('a named box that is not a password box a person can see, or that is not on the page, fills nothing at all', async t => {
  const chrome = await browser(t);
  const page = chrome.url('phone.example.com:PORT/api-password');
  const before = { allowed_ip: '203.0.113.7', new_password: '', confirm_password: '', note: '', hidden_password: '' };
  await chrome.open('https://phone.example.com:PORT/api-password');
  for (const [named, error] of [
    ['input[name=hidden_password]', /: input\[name=hidden_password\] is hidden: show/],
    ['#nowhere', /: #nowhere is not on it$/],
    ['###', /: ### is not a CSS selector$/]
  ]) {
    const result = await chrome.fill({ host: 'example.com', password: undefined, username: undefined,
      boxes: { selectors: ['#new_password', named], password: PASSWORD } });
    assert.equal(result.code, 0, named);
    assert.equal(result.reply.ok, false, named);
    assert.match(result.reply.error, error, named);
    assert.deepEqual(await chrome.values(page), before, named);
  }

  await chrome.open('https://phone.example.net:PORT/api-password');
  const elsewhere = await chrome.fill({ host: 'example.com', password: undefined, username: undefined,
    boxes: { selectors: ['#new_password'], password: PASSWORD } });
  assert.equal(elsewhere.reply.ok, false);
  assert.match(elsewhere.reply.error, /not on example\.com over https/);
});

// Whether `text` shows `value` as a whole: a card's digits or a CVC, never a
// part of a longer number such as the test server's port (':40917/' is not '917').
// Only digits bound it: 'cvc482' shows '482'.
const shows = (text, value) => new RegExp(`(?<!\\d)${value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}(?!\\d)`).test(String(text));
// A card number shown whole, or its first four digits shown apart from the rest.
const showsCard = (text, card) => shows(text, card) || shows(text, card.slice(0, 4));

test('a value shown is told from the same digits inside a port (no browser)', () => {
  const said = '{"ok":true,"filled":["masked box #v"],"url":"https://pay.example.test:40917/cf"}';
  assert.deepEqual([shows(said, '917'), shows(said, '4091'), shows('CVC 917.', '917'), shows('cvc482', '482'), shows('card 4111 1111 1111 1111', '4111 1111 1111 1111')],
    [false, false, true, true, true]);
  const card = '4111111111111111';
  assert.deepEqual([showsCard(said.replace('40917', '41112'), card), showsCard(`#${card}`, card), showsCard('4111 - 1111', card)], [false, true, true]);
});

test('named text/tel/number boxes mask and refuse echo', async t => {
  const ch = await browser(t), eq = assert.deepEqual, H = 'pay.example.test:PORT';
  const o = ch.url(H), pg = `${o}/cf`, c1 = '4111111111111111', c2 = '5222222222222222', P = '-webkit-text-security';
  const cdp = async (m, p, u = pg) => ch.call((await ch.targets()).find(e => e.url.startsWith(u)), m, p);
  const ev = async (e, u = pg, x = {}) => (await cdp('Runtime.evaluate', { expression: e, returnByValue: true, ...x }, u)).result.value;
  const cap = async () => (await cdp('Page.captureScreenshot', { format: 'png' })).data;
  const op = (p = '/cf') => ch.open(`https://${H}${p}`), fl = (s, p) => ch.screenFill(o, { boxes: { selectors: s, password: p } }), tx = (u = pg) => ev('document.body.innerText', u);
  const plain = async v => { await op(); await ev('m.focus()'); await cdp('Input.insertText', { text: v }); return cap(); };
  assert.notEqual(await plain(c1), await plain(c2));
  for (const [s, k, a, b] of [['#c', 'c', c1, c2], ['#v', 'v', '482', '917']]) {
    const shot = async (v, st) => {
      await op(); const r = await fl([s], v);
      eq([r.reply, shows(r.said, v), (await ch.values(pg))[k], shows(await tx(), v)], [{ ok: true, filled: [`masked box ${s}`], url: pg }, false, v, false], s);
      assert.ok((await ev('ms')).length && (await ev('ms')).every(x => x === 'disc'), s);
      if (st) await ev(`new Promise(r=>{${k}.style.removeProperty('${P}');requestAnimationFrame(r);})`, pg, { awaitPromise: true });
      return cap();
    };
    assert.equal(await shot(a), await shot(b), s);
  }
  for (const bad of ['#t', '#e', '#h', '#nowhere']) {
    await op(); const r = await fl(['#c', bad], c1);
    eq([r.reply.ok, showsCard(r.said, c1), (await ch.values(pg)).c, await ev(`c.style.getPropertyValue('${P}')`)], [false, false, '', ''], bad);
  }
  await op();
  eq([(await fl(['#input_12_cc_number'], c1)).reply.ok, (await fl(['#input_12_cc_ccv'], '482')).reply.ok,
    await ev('[input_12_cc_number.type,input_12_cc_ccv.type]'), showsCard(await tx(), c1),
    await ev('f.requestSubmit(),[sent["q12_productAnd[cc_number]"],sent["q12_productAnd[cc_ccv]"]]')], [true, true, ['password', 'password'], false, [c1, '482']]);
  for (const [p, v] of [['/cp', '4111 1111 1111 1111'], ['/ci', '4111-1111-1111-1111']]) {
    const u = o + p; await op(p); const r = await fl(['#c'], v);
    eq([r.reply, showsCard(r.said, c1), showsCard(await tx(u), c1)], [{ ok: false, error: 'the page shows the value outside the box; not filled' }, false, false], p);
    if (p === '/cp') assert.equal((await ch.values(u)).c, '');
  }
  const { runInNewContext: R } = await import('node:vm');
  let f = 0, b = { tagName: 'INPUT', type: 'text', closest: () => 0, checkVisibility: () => 1, getBoundingClientRect: () => ({ width: 9, height: 9, right: 9, bottom: 9 }), style: { setProperty() {}, getPropertyValue: () => '', getPropertyPriority: () => '' }, focus() { f = 1; }, select() {} };
  const vm = x => R(`${FILL_BOXES}"a.test",["#c"],{"box":0,"stage":"ready"})`, { location: new URL('https://a.test/'), document: { querySelector: () => x }, getComputedStyle: () => ({ clip: '', clipPath: '', getPropertyValue: () => 'none' }), scrollX: 0, scrollY: 0 });
  const n = { ...b, value: '9' }; Object.defineProperty(n, 'type', { get: () => 'number', set() {} });
  eq([vm(b).ready, vm(n).ready, n.value, structuredClone(vm({ ...b, type: 'email' }).refused), f], [false, false, '', [['#c', 'type']], 0]);
});

test('a card box in a form section not shown yet is refused as hidden; once shown, it is filled masked', async t => {
  const ch = await browser(t), H = 'pay.example.test:PORT', o = ch.url(H), page = `${o}/paged`, card = '4111111111111111';
  const fl = () => ch.screenFill(o, { boxes: { selectors: ['#input_12_cc_number'], password: card } });
  await ch.open(`https://${H}/paged`);
  const hidden = await fl();
  assert.match(hidden.reply.error, /^Nothing was filled\.\n- frame 1 of 1, \S+: #input_12_cc_number is hidden: show its part/);
  assert.deepEqual([hidden.reply.ok, (await ch.values(page)).cc], [false, '']);
  await ch.call((await ch.targets()).find(e => e.url.startsWith(page)), 'Runtime.evaluate', { expression: 'next.click()' });
  const shown = await fl();
  assert.deepEqual([shown.reply, (await ch.values(page)).cc], [{ ok: true, filled: ['password box #input_12_cc_number'], url: page }, card]);
});

test('without the mask extension, dots a page strips come back, and a value copied into another box is refused', async t => {
  const ch = await browser(t), H = 'pay.example.test:PORT', o = ch.url(H), c1 = '4111111111111111', c2 = '5222222222222222';
  const fl = async (p, v) => { await ch.open(`https://${H}${p}`); return (await ch.screenFill(o, { boxes: { selectors: ['#c'], password: v } })).reply; };
  const shot = async v => {
    assert.deepEqual(await fl('/strip-dots', v), { ok: true, filled: ['masked box #c'], url: `${o}/strip-dots` });
    return (await ch.call((await ch.targets()).find(e => e.url.startsWith(`${o}/strip-dots`)), 'Page.captureScreenshot', { format: 'png' })).data;
  };
  assert.equal(await shot(c1), await shot(c2));
  assert.deepEqual([await fl('/copy-box', c1), await ch.values(`${o}/copy-box`)],
    [{ ok: false, error: 'the page shows the value outside the box; not filled' }, { c: '', m: '' }]);
  assert.deepEqual([(await fl('/copy-pw', c1)).ok, await ch.values(`${o}/copy-pw`)], [true, { c: c1, m: c1 }]);
});

test('the fill reads other boxes for an echo, and keeps the dots on a box a page strips them from (no browser)', async () => {
  const { runInNewContext: R } = await import('node:vm'), P = '-webkit-text-security';
  const style = () => { const v = {}; return { setProperty: (k, x, i) => { v[k] = [x, i]; }, removeProperty: k => { delete v[k]; },
    getPropertyValue: k => v[k]?.[0] ?? '', getPropertyPriority: k => v[k]?.[1] ?? '' }; };
  const box = (type, value) => ({ tagName: 'INPUT', type, value, style: style(), closest: () => 0, checkVisibility: () => 1,
    getBoundingClientRect: () => ({ width: 9, height: 9, right: 9, bottom: 9 }), focus() { doc.activeElement = this; }, select() {} });
  const c = box('text', '1'), m = box('text', '4111'), pw = box('password', '5222'), dots = box('text', '6011'), seen = [];
  dots.style.setProperty(P, 'disc', 'important');
  let named = c;
  const doc = { body: { innerText: 'Pay' }, querySelector: () => named, querySelectorAll: () => [c, m, pw, dots] };
  const run = step => R(`${FILL_BOXES}"a.test",["#c"],${JSON.stringify(step)})`, { location: new URL('https://a.test/'), document: doc,
    getComputedStyle: e => ({ clip: '', clipPath: '', getPropertyValue: k => e.style?.getPropertyValue(k) ?? '' }), scrollX: 0, scrollY: 0,
    MutationObserver: class { constructor(f) { this.f = f; } observe(e, o) { seen.push([this.f, e, o]); } } });
  // Only the frame filled leaves its named box out: another frame's box of that name was never filled.
  assert.deepEqual([run({ stage: 'text', own: true }).text.split('\n'), run({ stage: 'text' }).text.split('\n')], [['Pay', '4111'], ['Pay', '1', '4111']]);
  named = pw;
  assert.equal(run({ box: 0, stage: 'ready' }).ready, true);
  pw.type = 'text';
  for (const [f, e] of seen) if (e === pw) f([]);
  assert.deepEqual([pw.style.getPropertyValue(P), pw.style.getPropertyPriority(P)], ['disc', 'important'], 'a password box the page turns to text');
  named = c;
  assert.equal(run({ box: 0, stage: 'ready' }).ready, true);
  for (const strip of [() => c.style.removeProperty(P), () => c.style.setProperty(P, 'disc', '')]) {
    strip();
    for (const [f, e] of seen) if (e === c) f([]);
    assert.deepEqual([c.style.getPropertyValue(P), c.style.getPropertyPriority(P)], ['disc', 'important']);
  }
});

test('delayed or blur echo is cleared and refused; short CVC and adjacent digits are not false positives', async t => {
  const ch = await browser(t);
  const H = 'pay.example.test:PORT', o = ch.url(H), c1 = '4111111111111111';
  const ev = async (e, u) => (await ch.call((await ch.targets()).find(x => x.url.startsWith(u)), 'Runtime.evaluate', { expression: e, returnByValue: true })).result.value;
  const fl = (s, p) => ch.screenFill(o, { boxes: { selectors: s, password: p } });
  const ECHOED = 'the page shows the value outside the box; not filled';
  for (const p of ['/card-delay', '/card-blur', '/card-exp']) {
    const u = o + p;
    await ch.open(`https://${H}${p}`);
    const r = await fl(['#c'], c1);
    assert.deepEqual([r.reply, showsCard(r.said, c1), (await ch.values(u)).c, showsCard(await ev('document.body.innerText', u), c1)],
      [{ ok: false, error: ECHOED }, false, '', false], p);
  }
  const price = `${o}/card-price`;
  await ch.open(`https://${H}/card-price`);
  assert.deepEqual([(await fl(['#v'], '123')).reply.ok, (await fl(['#c'], '123456')).reply.ok, await ch.values(price)],
    [true, true, { c: '123456', v: '123' }]);
  const token = `${o}/card-token`;
  await ch.open(`https://${H}/card-token`);
  const echoed = await fl(['#c'], '123456');
  assert.deepEqual([echoed.reply, (await ch.values(token)).c], [{ ok: false, error: ECHOED }, '']);
});

// The vault's own browser extension keeps its passphrase box in its own frame,
// on its own origin, inside the vault site's page. An unpacked extension stands
// in for it, given the published extension's public key, so that Chromium gives
// it the same id the fill pins.
//
// The key is Passbolt's public key, the publisher proof in the CRX3 header of
// the Chrome Web Store's own download of version 5.19.0
// (https://clients2.google.com/service/update2/crx?response=redirect&prodversion=131.0&acceptformat=crx3&x=id%3Ddidegimhafipceonhjepacocaffmoppf%26uc).
// Its id is sha256 of that DER key, its first 32 hex digits mapped 0-f to a-p:
// didegimhafipceonhjepacocaffmoppf. Only the public key is kept; nothing else of the CRX.
const VAULT_EXTENSION = 'chrome-extension://didegimhafipceonhjepacocaffmoppf';
const VAULT_EXTENSION_KEY = 'MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAs5nqGEHEpWtyuON/Im+FRDxH8G1nn52Nf9g6TWAF6umCT7VDTYG+8tvoerV0EbzS9J9slQEyZX6KK2fSd1mC83PkR3WbRSbQIV83EPXoZu439t4oJKqFJsiEcxh0bnlaQhJf41K9BG2eHD1BXfI5yx9Ng7UfpEnJY/hYI0AE/dUMxLdnjQlRmEw3DI+kMMwUhvPAtJwIcMkIgQ12dGwab4OhN17ydEu5y3CBVDtlLuTqIUqropk2a0u291r7MIPpQu/I5GZb0C00E/ole7fIlysO4CJnYnfm7qAoP/IqzyRGvwt6pDnd1nCuuc8F+IyY+4Sdkm0RPZjlx57JQGHjEwIDAQAB'; // gitleaks:allow (a public key, the publisher's, from its CRX)

async function extension(key) {
  const dir = await privateDir('omakase-extension-');
  await writeFile(join(dir, 'manifest.json'), JSON.stringify({ manifest_version: 3, name: 'Vault box', version: '1', key,
    web_accessible_resources: [{ resources: ['box.html'], matches: ['<all_urls>'] }] }));
  await writeFile(join(dir, 'box.html'), '<title>box</title><input type="password" name="passphrase">');
  return dir;
}
const otherKey = () => execFileSync('sh', ['-c', 'openssl genrsa 2048 2>/dev/null | openssl rsa -pubout -outform DER 2>/dev/null | base64 -w0']).toString();
// An extension's id, as Chromium gives it from its key.
const extensionId = key => [...createHash('sha256').update(Buffer.from(key, 'base64')).digest('hex').slice(0, 32)]
  .map(digit => String.fromCharCode(97 + parseInt(digit, 16))).join('');

test('the stand-in\'s key gives the pinned id', () => {
  assert.equal(extensionId(VAULT_EXTENSION_KEY), 'didegimhafipceonhjepacocaffmoppf');
});
const VAULT = 'vault.example.test:PORT';

test('on the saved origin, the vault extension\'s own frame gets the passphrase, and nothing prints it', async t => {
  const chrome = await browser(t, { extensions: [await extension(VAULT_EXTENSION_KEY)] });
  const box = `${VAULT_EXTENSION}/box.html`;
  await chrome.open(`https://${VAULT}/outer?frame=${encodeURIComponent(box)}`);
  assert.ok((await chrome.targets()).some(each => each.type === 'iframe' && each.url === box), 'the extension\'s frame is its own target');

  const result = await chrome.screenFill(new URL(chrome.url(VAULT)).origin, { username: '', password: PASSWORD });
  assert.equal(result.reply?.ok, true, JSON.stringify(result));
  assert.deepEqual(await chrome.values(box), { passphrase: PASSWORD });
  assert.equal(result.said.includes(PASSWORD), false, 'the passphrase is never printed');
});

test('another extension\'s frame on the saved origin gets nothing', async t => {
  const key = otherKey();
  const chrome = await browser(t, { extensions: [await extension(key)] });
  const box = `chrome-extension://${extensionId(key)}/box.html`;
  assert.notEqual(extensionId(key), 'didegimhafipceonhjepacocaffmoppf');
  await chrome.open(`https://${VAULT}/outer?frame=${encodeURIComponent(box)}`);

  const result = await chrome.screenFill(new URL(chrome.url(VAULT)).origin, { username: '', password: PASSWORD });
  assert.notEqual(result.reply?.ok, true, JSON.stringify(result));
  assert.deepEqual(await chrome.values(box), { passphrase: '' });
});

test('the vault extension\'s frame in a page on another origin gets nothing', async t => {
  const chrome = await browser(t, { extensions: [await extension(VAULT_EXTENSION_KEY)] });
  const box = `${VAULT_EXTENSION}/box.html`;
  await chrome.open(`https://elsewhere.example.test:PORT/outer?frame=${encodeURIComponent(box)}`);

  const result = await chrome.screenFill(new URL(chrome.url(VAULT)).origin, { username: '', password: PASSWORD });
  assert.notEqual(result.reply?.ok, true, JSON.stringify(result));
  assert.deepEqual(await chrome.values(box), { passphrase: '' });
});

// No browser where the fill looks: it exits 3, so its caller says so, and
// says why on stderr, naming no address, page or value.
test('with no browser to reach, the fill exits 3 and says why in one line', async () => {
  const port = await absentPort('fill no browser');
  const home = await privateDir('omakase-fill-');
  const result = await new Promise(resolve => execFile(process.execPath, [join(GUEST, 'fill.mjs')],
    { env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: `http://127.0.0.1:${port}`, AGENT_TAB: 'agent-1',
      AGENT_SIGN_IN: JSON.stringify({ host: 'example.com', username: 'maya', password: PASSWORD }) } },
    (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout, stderr })));
  assert.equal(result.code, 3);
  assert.equal(result.stderr, "The browser's DevTools did not answer (TypeError ECONNREFUSED).\n");
  assert.equal(result.stdout, '');
});

// A browser that takes the tab's connection and never answers: the fill stops
// at its 15 seconds, exits 3, and says so on stderr, naming no address or page.
test('a fill the browser never answers stops at 15 seconds, exits 3 and says why', { timeout: 30000 }, async () => {
  const silent = createHttpServer((request, response) => {
    const ws = `ws://127.0.0.1:${silent.address().port}/devtools/page/tab-1`;
    response.end(JSON.stringify([{ id: 'tab-1', type: 'page', url: 'https://example.test/', webSocketDebuggerUrl: ws }]));
  });
  const held = [];
  silent.on('upgrade', (request, socket) => held.push(socket)); // takes the socket, never answers it
  await new Promise(resolve => silent.listen(0, '127.0.0.1', resolve));
  const home = await privateDir('omakase-fill-');
  await writeFile(join(home, '.visit-tab'), 'tab-1');
  await writeFile(join(home, '.visit-sign-in-tab'), 'tab-1');
  const result = await new Promise(resolve => execFile(process.execPath, [join(GUEST, 'fill.mjs'), '--screen-tab'],
    { env: { PATH: '/usr/bin:/bin', HOME: home, AGENT_CDP: `http://127.0.0.1:${silent.address().port}`,
      AGENT_SCREEN_ORIGINS: JSON.stringify(['https://example.test']) } },
    (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout, stderr })));
  held.forEach(socket => socket.destroy());
  silent.closeAllConnections();
  await new Promise(resolve => silent.close(resolve));
  assert.equal(result.code, 3);
  assert.equal(result.stderr, 'The fill stopped after 15 seconds: the browser did not answer in time.\n');
  assert.equal(result.stdout, '');
});

async function vaultExtension(key, { inject = false, scripted = false } = {}) {
  const dir = await privateDir('omakase-extension-');
  await writeFile(join(dir, 'manifest.json'), JSON.stringify({ manifest_version: 3, name: 'Vault box', version: '1', key,
    web_accessible_resources: [{ resources: ['login.html'], matches: ['<all_urls>'] }],
    ...(inject ? { content_scripts: [{ matches: ['https://vault.example.test/*'], js: ['inject.js'], run_at: 'document_idle' }] } : {}) }));
  const form = '<form id="enter-passphrase"><p class="login-user-email">someone@example.test</p>' +
    '<input type="password" id="passphrase" name="passphrase" autocomplete="off" placeholder="Passphrase">' +
    '<input type="checkbox" id="remember-me" name="remember-me"><button type="submit">Sign in</button></form>';
  await writeFile(join(dir, 'login.html'), scripted ? '<title>login</title><div id="root"></div><script src="login.js"></script>' : `<title>login</title>${form}`);
  await writeFile(join(dir, 'login.js'), `document.getElementById('root').innerHTML = ${JSON.stringify(form)};`);
  await writeFile(join(dir, 'inject.js'), "const frame = document.createElement('iframe'); frame.id = 'vault-iframe-login';" +
    "frame.style.cssText = 'position:fixed;top:0;left:0;width:100%;height:100%;border:0';" +
    "frame.src = chrome.runtime.getURL('login.html?port=1'); document.body.appendChild(frame);");
  return dir;
}

for (const [label, options, path] of [['in the page', {}, 'vault-login'], ['injected by the extension', { inject: true }, 'vault-plain'],
  ['injected and drawn by script', { inject: true, scripted: true }, 'vault-plain'],
  ['in the page, through cdp.mjs', { pipe: true }, 'vault-login'], ['injected, through cdp.mjs', { inject: true, scripted: true, pipe: true }, 'vault-plain']]) {
  test(`VF a vault page with its own email box: the pinned extension's passphrase box (${label}) gets the password`, async t => {
    const chrome = await browser(t, { extensions: [await vaultExtension(VAULT_EXTENSION_KEY, options)], throughPipe: Boolean(options.pipe) });
    const login = `${VAULT_EXTENSION}/login.html`;
    const frame = options.inject ? `${login}?port=1` : login;
    await chrome.open(`https://${VAULT}/${path}?frame=${encodeURIComponent(frame)}`);
    await waitFor(async () => (await chrome.targets()).some(each => each.url.startsWith(login)), 5000, `extension target ${login} not up`);
    const listed = (await chrome.targets()).map(each => `${each.type} ${each.url.replace(/:\d+/, '')}`);
    const result = await chrome.screenFill(new URL(chrome.url(VAULT)).origin, { username: 'someone@example.test', password: PASSWORD });
    const said = { checked: result.checked, reply: result.reply, listed };
    assert.equal(result.reply?.ok, true, JSON.stringify(said));
    assert.deepEqual(await chrome.values(login), { passphrase: PASSWORD, 'remember-me': 'on' }, JSON.stringify(said));
    assert.ok(result.reply.filled.includes('password'), JSON.stringify(said));
  });
}

// cdp.mjs refuses to run as root (cdp.mjs:31), and CI's container runs as
// root: there it runs as nobody, as on a Sprite it runs as the desktop user,
// owning its directory and the extensions it loads. Their private parent opens
// to traversal only, so nobody reaches them and lists nothing.
async function unprivileged(dir, flags) {
  if (process.getuid?.() !== 0) return {};
  const [uid, gid] = ['-u', '-g'].map(flag => Number(execFileSync('id', [flag, 'nobody'], { encoding: 'utf8' })));
  const extensions = flags.flatMap(flag => flag.startsWith('--load-extension=') ? flag.slice('--load-extension='.length).split(',') : []);
  await chmod(dirname(dir), 0o711);
  execFileSync('chown', ['-R', `${uid}:${gid}`, dir, ...extensions]);
  return { uid, gid };
}

// The screen's own path: cdp.mjs on Chromium's pipe, as on a Sprite.
async function piped(t, dir, flags) {
  const keep = flags.filter(flag => !/^--(user-data-dir|remote-debugging-(port|address)|no-first-run)|^about:blank$/.test(flag));
  const wrapper = join(dir, 'chromium');
  await writeFile(wrapper, `#!/bin/sh\nexec ${CHROMIUM} ${keep.map(flag => `'${flag}'`).join(' ')} "$@" 2>/dev/null\n`, { mode: 0o755 });
  const token = 'ab'.repeat(32);
  const home = join(dir, 'cdp-home');
  await mkdir(home);
  const cdpChild = spawnGroup(t, process.execPath, [join(GUEST, 'cdp.mjs'), '--port', '0', '--chromium', wrapper, '--no-sandbox'], { env: { PATH: '/usr/bin:/bin', HOME: home, SPRITE_CDP_TOKEN: token,
    PI_DESKTOP_PROFILE_DIR: join(dir, 'profile') },
  // Its stderr comes through, so a refusal (cdp.mjs refuses root) names itself.
  stdio: ['ignore', 'pipe', 'inherit'], ...(await unprivileged(dir, flags)) });
  const port = await listenCdpPort(cdpChild);
  const cdp = `http://127.0.0.1:${port}/${token}`;
  for (const deadline = Date.now() + 15000; Date.now() < deadline; await pause(100)) {
    const ok = await fetch(`${cdp}/json/version`).then(response => response.ok, () => false);
    if (ok) return cdp;
  }
  assert.fail('cdp.mjs did not answer');
}

test('VF2 a username alone is never reported filled while a password box waits in a frame the fill cannot reach', async t => {
  const key = otherKey();
  const chrome = await browser(t, { extensions: [await vaultExtension(key)] });
  const login = `chrome-extension://${extensionId(key)}/login.html`;
  await chrome.open(`https://${VAULT}/vault-login?frame=${encodeURIComponent(login)}`);
  const result = await chrome.screenFill(new URL(chrome.url(VAULT)).origin, { username: 'someone@example.test', password: PASSWORD });
  assert.deepEqual(await chrome.values(login), { passphrase: '', 'remember-me': 'on' });
  assert.notEqual(result.reply?.ok, true, JSON.stringify({ checked: result.checked, reply: result.reply }));
  // The reason says what each frame was: the page's checked, the extension's not, with its password box.
  const lines = result.reply.error.split('\n');
  assert.ok(lines.includes(`- ${new URL(chrome.url(VAULT)).origin}: attached, checked, no password box`), result.reply.error);
  assert.ok(lines.includes(`- chrome-extension://${extensionId(key)}: attached, not checked, a password box`), result.reply.error);
});

test('a refusal names each frame by its origin only: never a frame\'s path or query, nor the page\'s', async t => {
  const key = otherKey();
  const chrome = await browser(t, { extensions: [await vaultExtension(key)] });
  const login = `chrome-extension://${extensionId(key)}/login.html`;
  await chrome.open(`https://${VAULT}/vault-login?frame=${encodeURIComponent(`${login}?made-up-query=kept-out`)}`);
  await waitFor(async () => (await chrome.targets()).some(each => each.url.startsWith(login)), 5000, `extension target ${login} not up`);
  const result = await chrome.screenFill(new URL(chrome.url(VAULT)).origin, { username: 'someone@example.test', password: PASSWORD });
  assert.equal(result.reply?.ok, false, JSON.stringify(result.reply));
  for (const kept of ['login.html', 'made-up-query', 'kept-out', 'vault-login', 'frame=', '?']) assert.ok(!result.reply.error.includes(kept), `${kept} is in: ${result.reply.error}`);
  assert.match(result.reply.error, new RegExp(`^- chrome-extension://${extensionId(key)}: `, 'm'));
});

test('a username-first page on the screen, with no frame the fill could not check, still gets the username', async t => {
  const chrome = await browser(t);
  await chrome.open('https://accounts.example.com:PORT/username-first');
  const result = await chrome.screenFill(new URL(chrome.url('accounts.example.com:PORT')).origin, { username: 'maya', password: PASSWORD });
  assert.deepEqual(result.reply, { ok: true, filled: ['username'], url: chrome.url('accounts.example.com:PORT/username-first') }, result.said);
  assert.deepEqual(await chrome.values(chrome.url('accounts.example.com:PORT/username-first')), { account: 'maya', q: '' });
});

test('a sign-in two frames deep, each frame from another site, is filled: every frame is attached before the fill looks', async t => {
  const chrome = await browser(t);
  const frame = chrome.url('idmsa.example.com:PORT/plain');
  const middle = chrome.url(`mid.example.net:PORT/outer?frame=${encodeURIComponent(frame)}`);
  await chrome.open(`https://www.example.org:PORT/outer?frame=${encodeURIComponent(middle)}`);
  for (const deadline = Date.now() + 5000; !(await chrome.targets()).some(each => each.type === 'iframe' && each.url === frame) && Date.now() < deadline;) await pause(50);
  assert.ok((await chrome.targets()).some(each => each.type === 'iframe' && each.url === frame), 'the inner frame runs in its own process');
  const result = await chrome.fill({ host: 'idmsa.example.com' });
  assert.deepEqual(result.reply, { ok: true, filled: ['username', 'password'], url: frame }, result.stderr);
  assert.deepEqual(await chrome.values(frame), { user: 'maya', pass: PASSWORD });
});

// Loaded into the fill (--import): every frame tree asked of a frame in another
// process fails, as for a frame the browser cannot describe, and so does the
// browser's list of targets, so only the unreadable tree tells of the frame.
const UNREADABLE_TREES = `const Base = globalThis.WebSocket;
globalThis.WebSocket = class extends Base {
  send(text) {
    const message = JSON.parse(text);
    if (message.method !== 'Target.getTargets' && (message.method !== 'Page.getFrameTree' || !message.sessionId)) return super.send(text);
    const data = JSON.stringify({ id: message.id, sessionId: message.sessionId, error: { code: -32000, message: 'unreadable' } });
    setTimeout(() => this.dispatchEvent(new MessageEvent('message', { data })), 0);
  }
};
`;

test('a username alone is never reported filled when a frame\'s tree cannot be read: the password box may be there', async t => {
  const key = otherKey();
  const chrome = await browser(t, { extensions: [await vaultExtension(key)] });
  const login = `chrome-extension://${extensionId(key)}/login.html`;
  await chrome.open(`https://${VAULT}/vault-login?frame=${encodeURIComponent(login)}`);
  await waitFor(async () => (await chrome.targets()).some(each => each.url.startsWith(login)), 5000, `extension target ${login} not up`);
  const dir = await privateDir('omakase-fill-unreadable-');
  await writeFile(join(dir, 'unreadable.mjs'), UNREADABLE_TREES);
  const result = await chrome.screenFill(new URL(chrome.url(VAULT)).origin, { username: 'someone@example.test', password: PASSWORD },
    { NODE_OPTIONS: `--import=${join(dir, 'unreadable.mjs')}` });
  assert.equal(result.reply?.ok, false, JSON.stringify({ checked: result.checked, reply: result.reply }));
  assert.match(result.reply.error, /frame the fill could not check/);
  assert.match(result.reply.error, /^- a frame whose list of frames could not be read: attached, not checked, password box not known$/m);
  assert.deepEqual(await chrome.values(chrome.url(`${VAULT}/vault-login`)), { username: '' });
});

// Loaded into the fill (--import): it never hears that a frame of another
// process was attached, so that frame is in no tree it reads.
const NEVER_ATTACHED = `const Base = globalThis.WebSocket;
globalThis.WebSocket = class extends Base {
  addEventListener(type, listener, ...rest) {
    if (type !== 'message') return super.addEventListener(type, listener, ...rest);
    return super.addEventListener(type, event => { if (!String(event.data).includes('"Target.attachedToTarget"')) listener(event); }, ...rest);
  }
};
`;

test('a frame of another process the fill was never attached to is still a frame it could not check, and the reason says so', async t => {
  const key = otherKey();
  const chrome = await browser(t, { extensions: [await vaultExtension(key)] });
  const login = `chrome-extension://${extensionId(key)}/login.html`;
  await chrome.open(`https://${VAULT}/vault-login?frame=${encodeURIComponent(login)}`);
  await waitFor(async () => (await chrome.targets()).some(each => each.url.startsWith(login)), 5000, `extension target ${login} not up`);
  const dir = await privateDir('omakase-fill-unattached-');
  await writeFile(join(dir, 'unattached.mjs'), NEVER_ATTACHED);
  const result = await chrome.screenFill(new URL(chrome.url(VAULT)).origin, { username: 'someone@example.test', password: PASSWORD },
    { NODE_OPTIONS: `--import=${join(dir, 'unattached.mjs')}` });
  assert.equal(result.reply?.ok, false, JSON.stringify({ checked: result.checked, reply: result.reply }));
  assert.match(result.reply.error, new RegExp(`^- chrome-extension://${extensionId(key)}: not attached, not checked, password box not known$`, 'm'));
  assert.deepEqual(await chrome.values(chrome.url(`${VAULT}/vault-login`)), { username: '' });
});

test('a refusal lists at most eight frames, then says how many more', async t => {
  const chrome = await browser(t);
  await chrome.open(`https://${VAULT}/many-frames`);
  const result = await chrome.screenFill(new URL(chrome.url(VAULT)).origin, { username: 'someone@example.test', password: PASSWORD });
  assert.equal(result.reply?.ok, false, JSON.stringify(result.reply));
  const lines = result.reply.error.split('\n').filter(line => line.startsWith('- '));
  assert.equal(lines.length, 9, result.reply.error);
  assert.equal(lines.at(-1), '- and 3 more');
  assert.equal(lines[0], `- ${new URL(chrome.url(VAULT)).origin}: attached, checked, no password box`);
});

// "No password box" means none found as the fill looked: one querySelector in
// the frame's document, so not inside a shadow root, and not one drawn later.
test('an unchecked frame with no password box says so', async t => {
  const chrome = await browser(t);
  const frame = chrome.url('elsewhere.example.net:PORT/unlabelled');
  await chrome.open(`https://${VAULT}/vault-login?frame=${encodeURIComponent(frame)}`);
  await waitFor(async () => (await chrome.targets()).some(each => each.url === frame), 5000, `frame target ${frame} not up`);
  const result = await chrome.screenFill(new URL(chrome.url(VAULT)).origin, { username: 'someone@example.test', password: PASSWORD });
  assert.equal(result.reply?.ok, false, JSON.stringify(result.reply));
  assert.ok(result.reply.error.split('\n').includes(`- ${new URL(frame).origin}: attached, not checked, no password box`), result.reply.error);
});

test('fill logs bad input parses and CDP auto-attach/isolated-world/evaluate errors without leaking secrets or origins', async t => {
  const home = await privateDir('omakase-fill-err-');
  const runFill = (args, env) => new Promise(resolve => execFile(process.execPath, [join(GUEST, 'fill.mjs'), ...args],
    { env: { PATH: '/usr/bin:/bin', HOME: home, ...env } }, (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout, stderr })));

  const badSignIn = await runFill([], { AGENT_SIGN_IN: '{secret-password-leak' });
  assert.equal(badSignIn.code, 1);
  assert.match(badSignIn.stderr, /fill: invalid sign-in input \(SyntaxError\)/);
  assert.doesNotMatch(badSignIn.stderr, /secret-password-leak/);

  const badOrigins = await runFill(['--screen-tab'], { AGENT_SCREEN_ORIGINS: '{secret-origin-leak' });
  assert.equal(badOrigins.code, 0);
  assert.match(badOrigins.stderr, /fill: invalid screen origins \(SyntaxError\)/);
  assert.doesNotMatch(badOrigins.stderr, /secret-origin-leak/);

  const { WebSocketServer } = await import('ws');
  await writeFile(join(home, '.visit-tab'), 'tab1');
  await writeFile(join(home, '.visit-sign-in-tab'), 'tab1');
  let port;
  const server = createHttpServer((request, response) => {
    if (request.url === '/json/list') {
      return void response.end(JSON.stringify([{
        id: 'tab1', type: 'page', url: 'https://signin.example.test/?secret=1',
        webSocketDebuggerUrl: `ws://127.0.0.1:${port}/devtools/page/tab1`
      }]));
    }
    response.writeHead(404).end();
  });
  const sockets = new WebSocketServer({ server });
  sockets.on('connection', socket => {
    let attachedIframe = false;
    let worldCalls = 0;
    socket.on('message', raw => {
      const { id, method, params, sessionId } = JSON.parse(raw);
      if (method === 'Target.setAutoAttach' && !sessionId) {
        if (!attachedIframe) {
          attachedIframe = true;
          socket.send(JSON.stringify({ method: 'Target.attachedToTarget', params: { sessionId: 's-iframe', targetInfo: { targetId: 'f-iframe', type: 'iframe' } } }));
        }
        return void socket.send(JSON.stringify({ id, result: {} }));
      }
      if (method === 'Target.setAutoAttach' && sessionId) {
        return void socket.send(JSON.stringify({ id, sessionId, error: { message: 'attach_boom' } }));
      }
      if (method === 'Page.getFrameTree') {
        const tree = sessionId
          ? {
            frame: { id: 'child-1', loaderId: 'l1', url: 'https://frame.example.test/?q=secret-form' },
            childFrames: [{ frame: { id: 'child-2', loaderId: 'l1', url: 'https://frame2.example.test/?q=secret-form' } }]
          }
          : { frame: { id: 'root-1', loaderId: 'l1', url: 'https://signin.example.test/?secret=1' } };
        return void socket.send(JSON.stringify({ id, sessionId, result: { frameTree: tree } }));
      }
      if (method === 'Page.createIsolatedWorld') {
        if (sessionId === 's-iframe' && params.frameId === 'child-1') return void socket.send(JSON.stringify({ id, sessionId, error: { message: 'world_boom' } }));
        if (sessionId === 's-iframe' && params.frameId === 'child-2') {
          worldCalls += 1;
          const ctxId = 20 + worldCalls;
          const frameId = worldCalls === 1 ? 'wrong-frame' : 'child-2';
          socket.send(JSON.stringify({ method: 'Runtime.executionContextCreated', sessionId, params: { context: { id: ctxId, name: 'agent-fill', uniqueId: `u${ctxId}`, auxData: { frameId } } } }));
          return void socket.send(JSON.stringify({ id, sessionId, result: { executionContextId: ctxId } }));
        }
        socket.send(JSON.stringify({ method: 'Runtime.executionContextCreated', params: { context: { id: 9, name: 'agent-fill', uniqueId: 'u9', auxData: { frameId: params.frameId } } } }));
        return void socket.send(JSON.stringify({ id, result: { executionContextId: 9 } }));
      }
      if (method === 'Runtime.evaluate') {
        if (sessionId === 's-iframe') return void socket.send(JSON.stringify({ id, sessionId, error: { message: 'eval_boom' } }));
        const value = /exact-origin|sites\.find/.test(params.expression)
          ? 'https://signin.example.test'
          : { filled: ['username'], url: 'https://signin.example.test/' };
        return void socket.send(JSON.stringify({ id, result: { result: { value } } }));
      }
      socket.send(JSON.stringify({ id, sessionId, result: {} }));
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  port = server.address().port;
  t.after(() => new Promise(resolve => { sockets.close(); server.close(resolve); server.closeAllConnections?.(); }));

  const probe = await runFill(['--screen-fill'], {
    AGENT_CDP: `http://127.0.0.1:${port}`,
    AGENT_SCREEN_SIGN_IN: JSON.stringify({
      signIn: { username: 'maya', password: 'secret-password-val' },
      target: { tab: 'tab1', origin: 'https://signin.example.test', root: 'root-1/l1', frames: ['root-1/l1'] }
    })
  });
  assert.equal(probe.code, 0, probe.stderr);
  assert.match(probe.stderr, /fill: iframe Target\.setAutoAttach failed:.*attach_boom/);
  assert.match(probe.stderr, /fill: Page\.createIsolatedWorld failed:.*world_boom/);
  assert.match(probe.stderr, /fill: password-check createIsolatedWorld failed:.*world_boom/);
  assert.match(probe.stderr, /fill: password-check Runtime\.evaluate failed:.*eval_boom/);
  assert.doesNotMatch(probe.stderr, /secret-form|secret=1|secret-password-val/);
});
