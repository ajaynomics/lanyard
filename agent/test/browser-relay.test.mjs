// An agent's own SSH computer whose browser is behind a kali-browser/1 relay
// at its own address, end to end on a fictional page: the computer's keyring
// with stand-in key files (only their paths are used), and a stand-in `ssh`
// that plays the relay's forced command: it reads one AGENT-COMMAND line and
// its JSON, plays ready.mjs, visit.mjs or fill.mjs, and ends with the
// spawner's agent/exit line. Nothing reaches a network, a real relay or a vault.
import assert from 'node:assert/strict';
import test from 'node:test';
import { existsSync, readFileSync } from 'node:fs';
import { chmod, mkdir, rm, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { privateDir } from './processes.mjs';
import { agentExtension } from '../extensions.mjs';
import { browserRelay, relayRunner } from '../browser-relay.mjs';
import { validComputer } from '../computers.mjs';

const PAGE = 'https://example.test/login';
const SECRET = 'made-up-password-7731';
const CHECK = 'exact-origin-v1';
// What the live relay sends for ready.mjs,
// verbatim: its line, the spawner's blank line, then the exit line.
const READY_OUTPUT = readFileSync(new URL('./fixtures/kali-ready.out', import.meta.url), 'utf8');
const READY = JSON.parse(READY_OUTPUT.split('\n')[0]);

// The relay, one connection per command. Its visit.mjs and fill.mjs answer as
// 5ecf3b0c's do, on one tab kept in `state`, including fill.mjs's own refusal
// of a tab off the sign-in's https host.
async function relayMachine({ ready, readyExit = 0 } = {}) {
  const readyOutput = ready === undefined ? READY_OUTPUT :
    `${JSON.stringify(ready)}\n\n${JSON.stringify({ jsonrpc: '2.0', method: 'agent/exit', params: { code: readyExit, stderr: '' } })}\n`;
  const root = await privateDir('relay-');
  const dir = join(root, 'ssh');
  // The computer's own keyring: its shell key, the relay's key and its trusted hosts.
  const keyring = join(dir, 'agents', 'agent-7');
  await mkdir(keyring, { recursive: true, mode: 0o700 });
  await writeFile(join(keyring, 'known_hosts'), 'pi-env-kali.example.test:2201 ssh-ed25519 AAAAfictional\n');
  await writeFile(join(keyring, 'id_ed25519'), 'stand-in shell key\n', { mode: 0o600 });
  await writeFile(join(keyring, 'relay_ed25519'), 'stand-in relay key\n', { mode: 0o600 });
  const log = join(root, 'log.jsonl');
  const spawnedLog = join(root, 'spawned.jsonl');
  const state = join(root, 'browser.json');
  await writeFile(state, JSON.stringify({ tab: null, title: '' }));
  const program = join(root, 'relay-ssh');
  await writeFile(program, `#!/usr/bin/env node
import { appendFileSync, readFileSync, writeFileSync } from 'node:fs';
const argv = process.argv.slice(2);
appendFileSync(${JSON.stringify(spawnedLog)}, JSON.stringify({ argv, env: process.env }) + '\\n');
const browser = JSON.parse(readFileSync(${JSON.stringify(state)}, 'utf8'));
let input = '';
process.stdin.setEncoding('utf8').on('data', part => {
  input += part;
  const lines = input.split('\\n');
  if (lines.length < 3) return;
  process.stdin.pause();
  const request = JSON.parse(lines[1]);
  appendFileSync(${JSON.stringify(log)}, JSON.stringify({ argv, hello: lines[0], request }) + '\\n');
  const [script, ...args] = request.args;
  const env = request.env ?? {};
  const exit = (code, out = '') => {
    if (code === null) return process.stdout.write(out, () => process.exit(0));
    process.stdout.write(out + '\\n' + JSON.stringify({ jsonrpc: '2.0', method: 'agent/exit', params: { code, stderr: '' } }) + '\\n');
    process.exit(0);
  };
  const answer = reply => exit(0, JSON.stringify(reply) + '\\n');
  if (script === '/opt/agent/ready.mjs') return exit(null, ${JSON.stringify(readyOutput)});
  if (script === '/opt/agent/visit.mjs') {
    writeFileSync(${JSON.stringify(state)}, JSON.stringify({ tab: args[0], title: 'Sign in' }));
    return exit(0, JSON.stringify({ title: 'Sign in', text: 'Example sign-in page', screenshot: Buffer.from('jpeg').toString('base64') }) + '\\n');
  }
  if (script !== '/opt/agent/fill.mjs') return exit(127);
  const signIn = JSON.parse(env.AGENT_SIGN_IN);
  const url = new URL(browser.tab);
  if (!(url.protocol === 'https:' && url.hostname === signIn.host))
    return answer({ ok: false, error: 'The tab visit_website last opened, ' + JSON.stringify(browser.title) + ', is on ' + url.protocol + '//' +
      url.hostname + ', not on ' + signIn.host + ' over https, so nothing was filled.' });
  answer({ ok: true, filled: ['username', 'password'], url: browser.tab });
});
`);
  await chmod(program, 0o700);
  const lines = file => existsSync(file) ? readFileSync(file, 'utf8').trim().split('\n').map(line => JSON.parse(line)) : [];
  const browser = async change => writeFile(state, JSON.stringify({ ...JSON.parse(readFileSync(state, 'utf8')), ...change }));
  const target = { host: 'kali.example.test', port: 2201, user: 'relay', keyring: 'agent-7', computerUser: 'agent' };
  const relay = (grant = async () => target) => browserRelay(grant, { run: relayRunner({ dir, ssh: program }) });
  return { root, keyring, relay, target, browser, runs: () => lines(log), spawned: () => lines(spawnedLog) };
}

const api = { conversationId: 3, taskId: 7, callId: 'toolu_1', now: () => 0,
  snapshot: async () => ({ actorId: '1', workspaceId: '2', requests: {} }), commit: async () => {} };
const COMPUTER = { provider: 'ssh', host: 'agent-box.example.test', user: 'agent', folder: '/home/agent/work', keyring: 'agent-7', browserRelay: true };

// The forwarder the model calls, its Rails and vault stand-ins counting every touch.
function signInTool(relay, { sites = [PAGE] } = {}) {
  const vault = { tool: [], secret: [] };
  const extension = agentExtension({ digest: 'd', computer: COMPUTER,
    tools: [{ name: 'sign_in_with_saved_password', description: 'x', parameters: { type: 'object' } }] }, {
    invoke: async data => {
      vault.tool.push(data);
      return { status: 'done', isError: false, fill: true, result: { signIn: 'Example', site: sites[0], sites, step: 'sign_in', screenCheck: CHECK } };
    },
    signIn: async data => {
      vault.secret.push(data);
      return { site: sites[0], sites, host: 'example.test', username: 'avery', password: SECRET };
    },
    browserRelay: relay, invokeRetries: 0, invokeRetryMs: 1 });
  return { vault, fill: (args = { name: 'Example' }) => extension.tools[0].execute(args, api, {}) };
}

const scripts = runs => runs.map(run => run.request.args[0].replace('/opt/agent/', ''));

test('visit, then fill, a fictional https page through the relay at its own address, with strict trust in the computer\'s keyring', async () => {
  // The live relay's ready.mjs output, with its blank line, is what passes here.
  assert.deepEqual([READY.user, READY.uid], ['browser', 999]);
  const machine = await relayMachine();
  const relay = machine.relay();

  const visited = await relay.visit.execute({ url: PAGE }, api, {});
  assert.equal(visited.isError, undefined, JSON.stringify(visited));
  assert.match(visited.output[0].text, /^Visited https:\/\/example\.test\/login\nTitle: Sign in\n\nExample sign-in page$/);
  assert.equal(visited.output[1].type, 'image');

  const { vault, fill } = signInTool(relay);
  const filled = await fill();
  assert.equal(filled.isError, undefined, JSON.stringify(filled));
  assert.match(filled.output[0].text, /^Filled the username and password for Example on https:\/\/example\.test\/login\. Nothing was sent/);
  assert.equal(vault.tool[0].screenSignIn, undefined, 'the relay has no --screen-tab, so no exact-screen handshake');
  assert.deepEqual(vault.secret.map(asked => asked.screenCheck), [CHECK]);

  const runs = machine.runs();
  assert.deepEqual(scripts(runs), ['ready.mjs', 'visit.mjs', 'ready.mjs', 'ready.mjs', 'fill.mjs']);
  for (const run of runs) {
    assert.equal(run.hello, 'AGENT-COMMAND');
    assert.deepEqual(Object.keys(run.request).sort(), ['args', 'command', 'env']);
    assert.equal(run.request.command, 'node');
    assert.deepEqual(run.argv.slice(-6), ['-l', 'relay', '-p', '2201', '--', 'kali.example.test']);
    for (const option of ['BatchMode=yes', 'StrictHostKeyChecking=yes', 'UpdateHostKeys=no', 'GlobalKnownHostsFile=/dev/null',
      'HostKeyAlias=pi-env-kali.example.test:2201', `UserKnownHostsFile="${join(machine.keyring, 'known_hosts')}"`])
      assert.ok(run.argv.includes(option), option);
  }
  assert.deepEqual(runs.map(run => run.request.args[1]), [undefined, PAGE, undefined, undefined, undefined]);
  assert.deepEqual(runs.slice(0, -1).map(run => run.request.env), [{}, {}, {}, {}], 'only fill.mjs gets an AGENT_* value');
  assert.deepEqual(runs.at(-1).request.env, { AGENT_SIGN_IN: JSON.stringify({ host: 'example.test', username: 'avery', password: SECRET }) });
  assert.ok(runs.slice(0, -1).every(run => !JSON.stringify(run).includes(SECRET)), 'the password went only to fill.mjs');
  assert.ok(!JSON.stringify(filled).includes(SECRET));
});

test('the shell key id_ed25519 is never offered to the relay: only relay_ed25519, and nothing runs without it', async t => {
  // A sidecar whose own home holds an id_ed25519 and whose environment names an agent.
  const home = await privateDir('home-');
  await mkdir(join(home, '.ssh'), { mode: 0o700 });
  await writeFile(join(home, '.ssh', 'id_ed25519'), 'stand-in home key\n', { mode: 0o600 });
  const saved = { HOME: process.env.HOME, SSH_AUTH_SOCK: process.env.SSH_AUTH_SOCK };
  Object.assign(process.env, { HOME: home, SSH_AUTH_SOCK: join(home, 'agent.sock') });
  t.after(() => { for (const [name, value] of Object.entries(saved)) value === undefined ? delete process.env[name] : process.env[name] = value; });

  const machine = await relayMachine();
  const relay = machine.relay();
  assert.equal((await relay.visit.execute({ url: PAGE }, api, {})).isError, undefined);
  assert.equal((await signInTool(relay).fill()).isError, undefined);
  const spawned = machine.spawned();
  assert.equal(spawned.length, 5);
  for (const { argv, env } of spawned) {
    assert.deepEqual(argv.slice(0, 2), ['-F', '/dev/null']);
    assert.deepEqual(argv.filter(word => /^Identit/.test(word)),
      ['IdentitiesOnly=yes', 'IdentityAgent=none', `IdentityFile="${join(machine.keyring, 'relay_ed25519')}"`]);
    assert.ok(!argv.some(word => word.includes('id_ed25519')), argv.join(' '));
    assert.equal(env.HOME, undefined, 'no HOME whose ~/.ssh could hold a key');
    assert.equal(env.SSH_AUTH_SOCK, undefined);
  }

  // The shell key and the trusted hosts are there; the relay's own key is not.
  const keyless = await relayMachine();
  await rm(join(keyless.keyring, 'relay_ed25519'));
  const without = keyless.relay();
  const visited = await without.visit.execute({ url: PAGE }, api, {});
  assert.equal(visited.isError, true);
  assert.match(visited.output[0].text, /isn't ready \(the relay did not answer\)/);
  const { vault, fill } = signInTool(without);
  assert.equal((await fill()).isError, true);
  assert.deepEqual([vault.tool, vault.secret, keyless.spawned()], [[], [], []], 'ssh is never spawned and the vault is never reached');
});

for (const [why, settings, said] of [
  ['ready.mjs exits non-zero', { ready: READY, readyExit: 3 }, /isn't ready/],
  ['another contract', { ready: { ...READY, contract: 'kali-browser/2' } }, /another contract/],
  ['the agent\'s own SSH user', { ready: { ...READY, user: 'agent' } }, /runs as the agent's own user/],
  ['root', { ready: { ...READY, uid: 0 } }, /runs as root/],
  ['DevTools not held', { ready: { ...READY, devtools: { held: false } } }, /DevTools/],
  ['DevTools held only truthily', { ready: { ...READY, devtools: { held: 'yes' } } }, /DevTools/]
]) {
  test(`${why}: visit and fill refuse, run nothing else and never reach the vault`, async () => {
    const machine = await relayMachine(settings);
    const relay = machine.relay();
    const visited = await relay.visit.execute({ url: PAGE }, api, {});
    assert.equal(visited.isError, true);
    assert.match(visited.output[0].text, said);
    assert.match(visited.output[0].text, /nothing was done\. Do not try again/);

    const { vault, fill } = signInTool(relay);
    const filled = await fill();
    assert.equal(filled.isError, true);
    assert.match(filled.output[0].text, said);
    assert.deepEqual([vault.tool, vault.secret], [[], []], 'no tool call to Rails, so no vault list, metadata or secret read');
    assert.deepEqual(scripts(machine.runs()), ['ready.mjs', 'ready.mjs']);
  });
}

test('a page that is not https, or none visited, is refused before the vault is read', async () => {
  const machine = await relayMachine();
  const relay = machine.relay();
  const { vault, fill } = signInTool(relay);
  assert.match((await fill()).output[0].text, /Open the sign-in page with visit_website/);
  await relay.visit.execute({ url: 'http://example.test/login' }, api, {});
  assert.match((await fill()).output[0].text, /not https/);
  assert.deepEqual([vault.tool, vault.secret], [[], []]);
  assert.ok(!scripts(machine.runs()).includes('fill.mjs'));
});

test('a page off the approved site is refused after approval but before the password is read', async () => {
  const machine = await relayMachine();
  const relay = machine.relay();
  await relay.visit.execute({ url: 'https://other.example.test/login' }, api, {});
  const { vault, fill } = signInTool(relay);
  const filled = await fill();
  assert.equal(filled.isError, true);
  assert.match(filled.output[0].text, /not on the saved sign-in's site/);
  assert.equal(vault.tool.length, 1);
  assert.deepEqual(vault.secret, []);
  assert.ok(!scripts(machine.runs()).includes('fill.mjs'));
});

test('a tab moved to another site after the visit: fill.mjs\'s own tab check refuses, and its words reach the agent', async () => {
  const machine = await relayMachine();
  const relay = machine.relay();
  await relay.visit.execute({ url: PAGE }, api, {});
  await machine.browser({ tab: 'https://elsewhere.test/login', title: 'Moved' });
  const filled = await signInTool(relay).fill();
  assert.equal(filled.isError, true);
  assert.equal(filled.output[0].text, 'The tab visit_website last opened, "Moved", is on https://elsewhere.test, not on example.test over https, so nothing was filled.');
  assert.equal(scripts(machine.runs()).at(-1), 'fill.mjs');
  assert.ok(!JSON.stringify(filled).includes(SECRET));
});

test('a security question or named password boxes stop before Rails', async () => {
  const machine = await relayMachine();
  const relay = machine.relay();
  await relay.visit.execute({ url: PAGE }, api, {});
  const { vault, fill } = signInTool(relay);
  assert.match((await fill({ name: 'Example', step: 'security_question' })).output[0].text, /Security questions/);
  assert.match((await fill({ name: 'Example', password_fields: ['#new'] })).output[0].text, /Named password boxes/);
  assert.deepEqual([vault.tool, vault.secret], [[], []]);
  assert.ok(!scripts(machine.runs()).includes('fill.mjs'));
});

test('without a grant from Rails, an invalid one, or the relay\'s host untrusted in this keyring, nothing is run', async () => {
  const machine = await relayMachine();
  for (const grant of [async () => null, ...[{ host: '-oProxyCommand=sh' }, { user: 'root;sh' }, { port: 0 }, { port: 65536 },
    { keyring: 'configured-review' }, { keyring: 'person-1' }, { keyring: 'agent-8' }, { computerUser: undefined }]
    .map(change => async () => ({ ...machine.target, ...change }))]) {
    const relay = machine.relay(grant);
    assert.equal((await relay.visit.execute({ url: PAGE }, api, {})).isError, true);
    const { vault, fill } = signInTool(relay);
    assert.equal((await fill()).isError, true);
    assert.deepEqual([vault.tool, vault.secret], [[], []]);
  }
  await rm(join(machine.keyring, 'known_hosts'));
  assert.equal((await machine.relay().visit.execute({ url: PAGE }, api, {})).isError, true);
  assert.deepEqual(machine.spawned(), []);
});

test('only an agent\'s own SSH computer that is not held declares the relay; install-managed SSH never does', () => {
  assert.deepEqual(validComputer(COMPUTER), COMPUTER);
  assert.deepEqual(validComputer({ ...COMPUTER, port: 2222 }), { ...COMPUTER, port: 2222 });
  assert.equal(validComputer({ ...COMPUTER, held: true }), undefined);
  assert.equal(validComputer({ ...COMPUTER, keyring: 'configured-review', folder: '/srv/work/avery' }), undefined);
  assert.equal(validComputer({ ...COMPUTER, keyring: 'person-4' }), undefined);
  assert.equal(validComputer({ ...COMPUTER, browserRelay: 'yes' }), undefined);
  assert.equal(validComputer({ ...COMPUTER, retainedBrowser: true }), undefined);
  assert.equal(validComputer({ ...COMPUTER, sshScreen: { display: ':0', port: 6080 } }), undefined);
});
