import assert from 'node:assert/strict';
import test from 'node:test';
import { readFile, readdir, readlink, realpath } from 'node:fs/promises';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { getCurrentTools } from '@earendil-works/pi-ai/utils/transcript';
import { createRuntime } from '../runtime.mjs';
import { railsStandIn, definition, LOCAL_COMPUTER } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

// The real case: a pipeline under the shell, and something it sent to the
// background, both still running when the limit comes. Killing only the shell
// would leave them behind. Each pid file is written only after what precedes it
// has run, so it says how far the command got before the limit.
const RUNAWAY = 'echo before-limit; echo $$ > shell.pid; sleep 30 & echo $! > sleep.pid; sleep 30 | cat';

const PROC_GONE = new Set(['ENOENT', 'ESRCH', 'EACCES']);
const readProc = path => readFile(path, 'utf8').catch(error => { if (PROC_GONE.has(error.code)) return ''; throw error; });
const readLinkProc = path => readlink(path).catch(error => { if (PROC_GONE.has(error.code)) return ''; throw error; });
const readIfPresent = path => readFile(path, 'utf8').catch(error => { if (error.code === 'ENOENT') return ''; throw error; });

// Every process of this machine in process group `group`; zombies are dead.
async function inGroup(group) {
  const found = [];
  for (const pid of await readdir('/proc')) {
    if (!/^\d+$/.test(pid)) continue;
    const stat = await readProc(`/proc/${pid}/stat`);
    const [state, , pgrp] = stat.slice(stat.lastIndexOf(')') + 2).split(' ');
    if (Number(pgrp) === group && state !== 'Z') found.push(Number(pid));
  }
  return found;
}
async function alive(pid) {
  const stat = await readProc(`/proc/${pid}/stat`);
  return stat !== '' && stat.slice(stat.lastIndexOf(')') + 2)[0] !== 'Z';
}
// Every live process running the command's own shell in `home`; another run's
// is in its own folder.
async function runningCommand(home) {
  const found = [], folder = await realpath(home);
  for (const pid of await readdir('/proc')) {
    if (!/^\d+$/.test(pid)) continue;
    const cmdline = await readProc(`/proc/${pid}/cmdline`);
    if (cmdline.includes(RUNAWAY) && await readLinkProc(`/proc/${pid}/cwd`) === folder && await alive(pid)) found.push(Number(pid));
  }
  return found;
}
function spritesEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}
// Whatever a failing run left, so a red test does not leave sleeps behind.
function sweep(t, folder) {
  t.after(async () => {
    for (const file of ['shell.pid', 'sleep.pid']) {
      const pid = Number(await readIfPresent(join(folder(), file)));
      if (pid > 0) { try { process.kill(file === 'shell.pid' ? -pid : pid, 'SIGKILL'); } catch (error) { if (error.code !== 'ESRCH') throw error; } }
    }
  });
}

async function run(t, { computer, config = {}, deps = {}, args, folder }) {
  const cwd = await privateDir('omakase-bash-limit-');
  const rails = railsStandIn();
  const seen = [];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), ...config }, {
    ...scriptedProvider([context => { seen.push(getCurrentTools(context.messages)); return message(call('bash', args), { stopReason: 'toolUse' }); },
      message('done')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: rails.invoke, ...deps });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const home = folder?.(id) ?? join(cwd, String(id));
  sweep(t, () => home);
  const started = Date.now();
  const sub = await runtime.submit(id, { ...scope, requestId: 'run', content: 'search everything', definition: definition({ computer }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  const result = (await runtime.entries(id, scope)).entries.find(entry => entry.role === 'toolResult');
  return { result, home, elapsed: Date.now() - started, tools: seen[0] };
}

// The limit is counted from before the command reaches its shell. It is long
// enough (3 seconds) for the shell to write shell.pid, its second line, so the
// group's kill is always checked: a run that never got there fails here,
// saying so, rather than passing with the group unchecked (hidden-gate sweep,
// slice 4). How far past that the command got is checked, not raced against.
async function assertKilled({ result, home, elapsed }, limit) {
  assert.ok(elapsed < 15000, `the command ran ${elapsed} ms`);
  assert.equal(result.isError, true, JSON.stringify(result));
  assert.match(result.content, new RegExp(`bash timed out after ${limit}\\b`), result.content);
  await waitFor(async () => (await runningCommand(home)).length === 0, 3000, 'runaway command did not exit', 25);
  const group = Number(await readIfPresent(join(home, 'shell.pid')));
  assert.ok(group > 0, 'the command never wrote shell.pid before its limit, so its process group went unchecked');
  assert.match(result.content, /before-limit/, 'the output so far');
  assert.equal(result.content.match(/before-limit/g)?.length, 1, 'direct bash keeps output once, not duplicated in diagnostics');
  await waitFor(async () => (await inGroup(group)).length === 0, 3000, 'process group did not exit', 25);
  const sleep = Number(await readIfPresent(join(home, 'sleep.pid')));
  if (sleep) await waitFor(async () => !(await alive(sleep)), 3000, 'background sleep did not exit', 25);
}

test('a bash call with no timeout gets the default limit; at it the whole process group is killed, and the agent sees why with the output so far', { timeout: 60000 }, async t => {
  const ran = await run(t, { computer: LOCAL_COMPUTER, config: { execution: 'trusted-local-single-tenant', limits: { bashTimeoutMs: 3000 } },
    args: { command: RUNAWAY } });
  await assertKilled(ran, '3 seconds');
});

test('on a Sprite, a model-given timeout kills the command\'s process group there, through the computer\'s daemon', { timeout: 60000 }, async t => {
  const root = await privateDir('omakase-bash-limit-sprites-');
  const api = await spritesStandIn(root);
  t.after(() => api.close());
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  const ran = await run(t, { computer: { provider: 'sprites', name: 'ss-limit' }, config: { sprites: { token: api.token, image: api.image } },
    deps: { onComputerLog: () => {} }, args: { command: RUNAWAY, timeout: 3 }, folder: id => api.homeOf(`ss-limit-c${id}`) });
  await assertKilled(ran, '3 seconds');
});

test('bash says its default and its cap; a longer timeout is cut to the cap, not refused', async t => {
  const { BASH_DEFAULT_TIMEOUT_SECONDS, BASH_TIMEOUT_CAP_SECONDS, bashTimeout, bashLimit } = await import('../bash-limit.mjs');
  assert.equal(BASH_DEFAULT_TIMEOUT_SECONDS, 600);
  // The cap is the default: longer work runs in the background and is polled,
  // under the run's 12-minute quiet limit (Conversation::QUIET_LIMIT).
  assert.equal(BASH_TIMEOUT_CAP_SECONDS, 600);
  assert.equal(bashTimeout(undefined, 600), 600);
  assert.equal(bashTimeout(45, 600), 45);
  assert.equal(bashTimeout(3600, 600), 600, 'an hour asked for is cut to 10 minutes');
  assert.equal(bashTimeout(7200, 600), 600);

  // Cut off at the cap, it says so in plain words, never silently. Pi Durable's
  // bash stands in, timing out as it does at the timeout it is handed.
  const handed = [];
  const bashAsked = bashLimit().wraps[0].wrap({ name: 'bash', description: 'Run a command.', parameters: {},
    execute: async args => { handed.push(args.timeout); throw new Error(`Command timed out after ${args.timeout} seconds`); } });
  const cut = await bashAsked.execute({ command: 'make everything', timeout: 3600 }, {}, {});
  assert.deepEqual(handed, [600], 'run with the cap, not the hour asked for');
  assert.equal(cut.isError, true);
  assert.equal(cut.diagnostics[0].message,
    'bash timed out after 10 minutes. Run long commands in the background: if you have helpers, start one with subagent, ' +
    'background: true, in a call of its own. Its commands have the same limit, so it splits the work or runs it with nohup and &. ' +
    'Its answer comes back to you as a message, so you need not check on it. Without helpers, use nohup and & and check on them.');
  // An optional summary for the person's view (Rails' call_title) is offered and never reaches the shell.
  assert.deepEqual(Object.keys(bashLimit().wraps[0].wrap({ name: 'bash', description: 'Run a command.', parameters: {} }).parameters.properties),
    ['command', 'timeout', 'summary']);
  const given = [];
  const summarized = bashLimit().wraps[0].wrap({ name: 'bash', description: 'Run a command.', parameters: {}, execute: async args => { given.push(args); return {}; } });
  await summarized.execute({ command: 'git status', summary: 'Check git status' }, {}, {});
  assert.deepEqual(given, [{ command: 'git status', timeout: 600 }]);
  // What is not a number of seconds stays the tool's own refusal.
  assert.equal(bashTimeout(-1, 600), -1);

  const { tools } = await run(t, { computer: LOCAL_COMPUTER, config: { execution: 'trusted-local-single-tenant' }, args: { command: 'echo quick' } });
  const bash = tools.find(tool => tool.name === 'bash');
  assert.match(bash.description, /10 minutes/);
  assert.match(bash.description, /at most 10 minutes/);
  assert.doesNotMatch(bash.description, /60 minutes/);
  assert.doesNotMatch(JSON.stringify(bash.parameters), /no default timeout/);
  await assert.rejects(createRuntime({ storePath: join(await privateDir('omakase-bash-limit-bound-'), 'state.sqlite'),
    execution: 'trusted-local-single-tenant', limits: { bashTimeoutMs: 600001 } }, scriptedProvider([])), /invalid_bound_bashTimeoutMs/);
});

async function runCodemode(t, script, bashTimeoutMs = 1000) {
  const cwd = await privateDir('omakase-bash-limit-cm-');
  let sent;
  const runtime = await createRuntime(
    { storePath: join(cwd, 'state.sqlite'), execution: 'trusted-local-single-tenant', limits: { bashTimeoutMs } },
    { ...scriptedProvider([
        message(call('codemode', { code: script }, { id: 'toolu_cm' }), { stopReason: 'toolUse' }),
        context => { sent = context.messages.at(-1); return message('done'); }
      ]),
      authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke, onComputerLog: () => {} }
  );
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sub = await runtime.submit(id, { ...scope, requestId: 'run', content: 'go', definition: definition({ computer: LOCAL_COMPUTER }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  return sent;
}
const textOf = msg => msg.content.filter(p => p.type === 'text').map(p => p.text).join('\n');

test('a capped bash inside codemode says bash timed out after the limit, uncaught and when caught by the script', { timeout: 60000 }, async t => {
  const uncaught = await runCodemode(t, "await tools.bash({ command: 'sleep 30' });");
  assert.equal(uncaught.isError, true);
  assert.match(textOf(uncaught), /bash timed out after 1 second\. Run long commands in the background/);

  const caught = await runCodemode(t, "try { await tools.bash({ command: 'sleep 30' }); return 'unexpected'; } catch (e) { return 'caught: ' + e.message; }");
  assert.equal(caught.isError, false);
  assert.match(textOf(caught), /caught: bash timed out after 1 second\. Run long commands in the background/);
});

test('a capped bash inside codemode rejects and keeps the retained output tail, truncated at direct bash\'s limit', { timeout: 60000 }, async t => {
  // Uncaught timeout: codemode fails and keeps what the command printed before timing out.
  const uncaught = await runCodemode(t, "await tools.bash({ command: 'echo before-codemode-limit; sleep 30' });", 1500);
  assert.equal(uncaught.isError, true);
  assert.match(textOf(uncaught), /before-codemode-limit/);

  // Caught timeout with >50 KiB / >2000 lines: rejects (no structuredOutput) with only the bounded tail.
  const noisy = "awk 'BEGIN { for (i = 1; i <= 2500; i++) printf \"line-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n\", i }'; sleep 30";
  const probeScript = [
    `try { await tools.bash({ command: ${JSON.stringify(noisy)} }); return JSON.stringify({ caught: false }); }`,
    "catch (error) {",
    "  const parts = error.message.split('\\n\\n');",
    "  const tail = parts.slice(1).join('\\n\\n');",
    "  return JSON.stringify({ caught: true, head: parts[0], tailBytes: tail.length,",
    "    tailLines: tail ? tail.split('\\n').length : 0, hasFirst: tail.includes('line-0001-'), hasLast: tail.includes('line-2500-') });",
    "}"
  ].join('\n');
  const caughtMsg = await runCodemode(t, probeScript, 2000);
  assert.equal(caughtMsg.isError, false);
  const out = textOf(caughtMsg);
  const info = JSON.parse(out.slice(out.indexOf('{'), out.lastIndexOf('}') + 1));
  assert.equal(info.caught, true, 'timed-out bash must still reject inside codemode');
  assert.match(info.head, /bash timed out after 2 seconds\. Run long commands in the background/);
  assert.equal(info.hasLast, true, 'kept the tail printed before timeout');
  assert.equal(info.hasFirst, false, 'dropped output before direct bash\'s cap');
  assert.ok(info.tailBytes > 0 && info.tailBytes <= 50 * 1024, `tailBytes ${info.tailBytes} exceeds 50 KiB cap`);
  assert.ok(info.tailLines > 0 && info.tailLines <= 2000, `tailLines ${info.tailLines} exceeds 2000-line cap`);
});
