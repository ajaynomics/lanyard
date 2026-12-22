// Background commands (bash-tasks.mjs), run for real on a local computer
// (computers.mjs localEnv, Pi Durable's NodeExecutionEnv): what they print,
// who may read and stop them, what ends them, and their bounds.
import assert from 'node:assert/strict';
import test from 'node:test';
import { readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { getCurrentTools } from '@earendil-works/pi-ai/utils/transcript';
import { bashTasks, BASH_TASK_TOOL, BASH_TASKS_EXTENSION, BASH_TASK_SECONDS, BASH_TASKS_PER_CONVERSATION,
  BASH_TASKS_PER_WORKSPACE, BASH_TASK_OUTPUT_CHARS, BASH_TASKS_KEPT_ENDED_WORKSPACE } from '../bash-tasks.mjs';
import { localEnv } from '../computers.mjs';
import { RESEARCH_TOOLS } from '../subagent.mjs';
import { createRuntime, validDefinition, ownToolNames } from '../runtime.mjs';
import { railsStandIn, definition, LOCAL_COMPUTER } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';
import { waitFor } from './wait-for.mjs';

const BOUND = 10_000;
const readIfPresent = path => readFile(path, 'utf8').catch(error => { if (error.code === 'ENOENT') return ''; throw error; });
// Zombies are dead: a container whose first process does not reap leaves the
// killed as zombies, which signal 0 still finds (bash-limit.test.mjs reads it so).
const PROC_GONE = new Set(['ENOENT', 'ESRCH', 'EACCES']);
const readProc = path => readFile(path, 'utf8').catch(error => { if (PROC_GONE.has(error.code)) return ''; throw error; });
async function alive(pid) {
  const stat = await readProc(`/proc/${pid}/stat`);
  return stat !== '' && stat.slice(stat.lastIndexOf(')') + 2)[0] !== 'Z';
}
const text = result => (result.output ?? []).map(block => block.text).join('') || (result.diagnostics ?? []).map(d => d.message).join('\n');

// A pipeline and something it put in the background, each writing its pid, so
// a stop is seen to end the whole group, not just the shell.
const LONG = 'echo started; echo $$ > shell.pid; sleep 30 & echo $! > sleep.pid; sleep 30 | cat';

// Each conversation's workspace, as the sidecar reads it from the conversation's scope (App).
async function setup(t, { workspaces = {}, ...options } = {}) {
  const root = await privateDir('omakase-bash-tasks-');
  const tasks = bashTasks({ workspaceOf: async id => id in workspaces ? workspaces[id] : 'one', ...options });
  t.after(() => tasks.close());
  const foreground = [];
  const bash = tasks.extension.wraps[0].wrap({ name: 'bash', description: 'Run a command.', parameters: { type: 'object', properties: { command: { type: 'string' } } },
    execute: async args => { foreground.push(args); return { output: [{ type: 'text', text: 'ran in the foreground' }] }; } });
  const tool = tasks.extension.tools[0];
  const envs = new Map();
  const apiOf = async conversationId => {
    if (!envs.has(conversationId)) envs.set(conversationId, await localEnv({ root, conversationId }));
    return { conversationId, env: envs.get(conversationId) };
  };
  const start = async (conversationId, args) => bash.execute({ background: true, ...args }, await apiOf(conversationId), ctx);
  const ask = async (conversationId, args) => tool.execute(args, await apiOf(conversationId), ctx);
  const home = conversationId => join(root, String(conversationId));
  const pids = async conversationId => ({ shell: Number(await readIfPresent(join(home(conversationId), 'shell.pid'))),
    sleep: Number(await readIfPresent(join(home(conversationId), 'sleep.pid'))) });
  // Whatever a failing test left running.
  t.after(async () => {
    for (const id of envs.keys()) {
      const { shell, sleep } = await pids(id);
      for (const pid of [shell && -shell, sleep].filter(Boolean)) { try { process.kill(pid, 'SIGKILL'); } catch {} }
    }
  });
  return { tasks, bash, tool, start, ask, pids, foreground };
}
const idOf = result => result.structuredOutput.taskId;
const started = async (pids, id) => waitFor(async () => { const seen = await pids(id); return seen.shell && seen.sleep ? seen : false; }, BOUND, 'the command did not start');
const ended = async ({ shell, sleep }) => waitFor(async () => !(await alive(shell)) && !(await alive(sleep)), BOUND, 'the command and what it started did not end');

test('bash with background: true returns at once with a task id; bash_task shows it running, then how it exited and what it printed', { timeout: 30_000 }, async t => {
  const { start, ask, foreground } = await setup(t);
  const before = Date.now();
  const result = await start(1, { command: 'echo first; sleep 1; echo second; exit 3', summary: 'Count' });
  assert.ok(Date.now() - before < 2000, 'it did not wait for the command');
  assert.match(idOf(result), /^bg-[0-9a-f]{8}$/);
  assert.match(text(result), new RegExp(`Started in the background as ${idOf(result)}; it stops after an hour`));
  assert.deepEqual(foreground, [], 'never run in the foreground too');
  assert.match(text(await ask(1, { action: 'status', task_id: idOf(result) })), /: running, /);

  await waitFor(async () => /exited with code 3/.test(text(await ask(1, { action: 'status', task_id: idOf(result) }))), BOUND, 'it did not exit');
  const status = text(await ask(1, { action: 'status', task_id: idOf(result) }));
  assert.match(status, /exited with code 3, .*: echo first; sleep 1; echo second; exit 3\n\nfirst\nsecond\n$/);
  assert.match(text(await ask(1, { action: 'list' })), new RegExp(`^${idOf(result)}: exited with code 3`));
});

test('without background: true, bash runs as before; a timed-out one is told it may run in the background', async t => {
  const tasks = bashTasks();
  const timedOut = { isError: true, diagnostics: [{ severity: 'error', code: 'timeout', message: 'bash timed out after 10 minutes.' }] };
  const bash = tasks.extension.wraps[0].wrap({ name: 'bash', description: 'Run a command.', parameters: { type: 'object', properties: {} },
    execute: async args => args.command === 'slow' ? timedOut : { output: [{ type: 'text', text: JSON.stringify(args) }] } });
  assert.equal(text(await bash.execute({ command: 'ls', background: false }, { conversationId: 1 }, ctx)), '{"command":"ls"}');
  const told = await bash.execute({ command: 'slow' }, { conversationId: 1 }, ctx);
  assert.equal(told.diagnostics[0].message, 'bash timed out after 10 minutes. Or run it again with background: true, for up to an hour, ' +
    'and check on it with bash_task.');
  t.after(() => tasks.close());
});

test("a task is its conversation's alone: another conversation can neither read nor stop it, and is told there is no such task", { timeout: 30_000 }, async t => {
  const { start, ask, pids } = await setup(t);
  const id = idOf(await start(1, { command: LONG }));
  const running = await started(pids, 1);

  for (const action of ['status', 'kill']) {
    const refused = await ask(2, { action, task_id: id });
    assert.equal(refused.isError, true);
    assert.equal(text(refused), `No background command ${id} in this conversation.`, 'the same as for a task that never was');
  }
  assert.equal(text(await ask(2, { action: 'list' })), 'No background commands in this conversation.');
  assert.ok(await alive(running.shell) && await alive(running.sleep), 'still running after the other conversation asked to kill it');
  assert.match(text(await ask(1, { action: 'status', task_id: id })), /: running, .*\n\nstarted\n/);
});

test('kill ends the command and everything it started, and says it was stopped', { timeout: 30_000 }, async t => {
  const { start, ask, pids } = await setup(t);
  const id = idOf(await start(1, { command: LONG }));
  const running = await started(pids, 1);
  const killed = text(await ask(1, { action: 'kill', task_id: id }));
  assert.match(killed, new RegExp(`^${id}: stopped, `));
  await ended(running);
});

test("the person's Stop for a conversation ends its tasks and only its own; closing the sidecar ends the rest and refuses new ones", { timeout: 30_000 }, async t => {
  const { tasks, start, ask, pids } = await setup(t);
  const one = idOf(await start(1, { command: LONG }));
  const two = idOf(await start(2, { command: LONG }));
  const [first, second] = [await started(pids, 1), await started(pids, 2)];

  await tasks.stop([1]);
  await ended(first);
  assert.match(text(await ask(1, { action: 'status', task_id: one })), /: stopped, /);
  assert.ok(await alive(second.shell), "the other conversation's keeps running");

  await tasks.close();
  await ended(second);
  assert.match(text(await ask(2, { action: 'status', task_id: two })), /: stopped, /);
  const refused = await start(2, { command: 'echo late' });
  assert.equal(refused.isError, true);
  assert.match(text(refused), /shutting down/);
});

// A Sprite is stopped only once nothing of its conversations still runs on it (runtime.stopComputer).
test('busy says whether any of these conversations has a task still running', { timeout: 30_000 }, async t => {
  const { tasks, start, pids } = await setup(t);
  assert.equal(tasks.busy([1]), false, 'nothing started');
  idOf(await start(1, { command: LONG }));
  const first = await started(pids, 1);
  assert.equal(tasks.busy([1]), true);
  assert.equal(tasks.busy(['1']), true, 'by id as a string too');
  assert.equal(tasks.busy([2, 3]), false, 'another conversation\'s task is not theirs');
  assert.equal(tasks.busy([2, 1]), true);
  await tasks.stop([1]);
  await ended(first);
  assert.equal(tasks.busy([1]), false, 'an ended task keeps nothing busy');
});

test('a task ends at its limit, the hour at most whatever timeout is asked for, and a stopped one is not rerun', { timeout: 30_000 }, async t => {
  const { start, ask, pids } = await setup(t, { seconds: 1 });
  const id = idOf(await start(1, { command: LONG, timeout: 30 }));
  const running = await started(pids, 1);
  await ended(running);
  await waitFor(async () => /timed out/.test(text(await ask(1, { action: 'status', task_id: id }))), BOUND, 'not said to have timed out');
  assert.equal(BASH_TASK_SECONDS, 3600);
  const refused = await start(1, { command: 'true', timeout: -1 });
  assert.equal(refused.isError, true);
  assert.match(text(refused), /positive number of seconds/);
});

// One workspace's commands never hold another's back.
test('at most 4 run in one conversation and 8 in one workspace; the next is refused in words and nothing is started, and another workspace still starts its own', { timeout: 30_000 }, async t => {
  assert.equal(BASH_TASKS_PER_CONVERSATION, 4);
  assert.equal(BASH_TASKS_PER_WORKSPACE, 8);
  const { start, ask } = await setup(t, { perWorkspace: 5, workspaces: { 4: 'two' } });
  for (let n = 0; n < 4; n++) assert.ok(idOf(await start(1, { command: 'sleep 30' })));
  const full = await start(1, { command: 'sleep 30' });
  assert.equal(full.isError, true);
  assert.match(text(full), /^4 background commands are already running here\. Wait for one to end, or stop one with bash_task\.$/);
  assert.equal(text(await ask(1, { action: 'list' })).split('\n').length, 4);

  assert.ok(idOf(await start(2, { command: 'sleep 30' })), 'another conversation may still start one');
  const busy = await start(3, { command: 'sleep 30' });
  assert.equal(busy.isError, true);
  assert.match(text(busy), /^5 background commands are already running in this workspace\. Wait for one to end, or stop one with bash_task\.$/);
  assert.equal(text(await ask(3, { action: 'list' })), 'No background commands in this conversation.');

  assert.ok(idOf(await start(4, { command: 'sleep 30' })), "another workspace's conversation is not held back");
});

test('a conversation whose workspace cannot be told is refused in words, and nothing is started', { timeout: 30_000 }, async t => {
  const { start, ask } = await setup(t, { workspaces: { 1: undefined } });
  const refused = await start(1, { command: 'sleep 30' });
  assert.equal(refused.isError, true);
  assert.equal(text(refused), "This conversation's workspace could not be read, so nothing was started. Try again in a moment.");
  assert.equal(text(await ask(1, { action: 'list' })), 'No background commands in this conversation.');
});

test('a task keeps only the end of its output, from a whole line, and says how much went', { timeout: 30_000 }, async t => {
  assert.equal(BASH_TASK_OUTPUT_CHARS, 32 * 1024);
  const { start, ask } = await setup(t, { outputChars: 1000 });
  const id = idOf(await start(1, { command: "awk 'BEGIN { for (i = 1; i <= 500; i++) printf \"line-%04d\\n\", i }'" }));
  await waitFor(async () => /exited with code 0/.test(text(await ask(1, { action: 'status', task_id: id }))), BOUND, 'it did not exit');
  const [head, kept] = text(await ask(1, { action: 'status', task_id: id })).split('\n\n');
  assert.match(head, /exited with code 0/);
  const [said, ...lines] = kept.trimEnd().split('\n');
  assert.match(said, /^\[\d+ earlier characters not kept\]$/);
  assert.ok(lines.join('\n').length <= 1000, 'within the bound');
  assert.equal(lines.at(-1), 'line-0500');
  assert.ok(lines.every(line => /^line-\d{4}$/.test(line)), 'every line whole');
  assert.equal(Number(said.match(/\d+/)[0]) + lines.join('\n').length + 1, 500 * 10, 'what went and what stayed add up');
});

test("the tools' schemas are fixed text, bash_task is not a research tool, and a helper gets neither", async () => {
  const shape = () => {
    const { extension } = bashTasks();
    const bash = extension.wraps[0].wrap({ name: 'bash', description: 'Run a command.', parameters: { type: 'object', properties: { command: { type: 'string' } } } });
    return JSON.stringify([extension.tools[0].name, extension.tools[0].description, extension.tools[0].parameters, bash.description, bash.parameters]);
  };
  assert.equal(shape(), shape());
  const { extension } = bashTasks();
  assert.equal(extension.name, BASH_TASKS_EXTENSION);
  assert.equal(extension.tools[0].name, BASH_TASK_TOOL);
  assert.deepEqual(extension.tools[0].parameters.properties.action.enum, ['list', 'status', 'kill']);
  assert.equal(RESEARCH_TOOLS.includes(BASH_TASK_TOOL), false);
  // bash says its own cap in minutes (bash-limit.test.mjs); the background hour is said in other words.
  const bash = extension.wraps[0].wrap({ name: 'bash', description: 'Commands stop after 10 minutes.', parameters: { type: 'object', properties: {} } });
  assert.match(bash.description, /runs for up to an hour;/);
  assert.doesNotMatch(JSON.stringify([bash.description, bash.parameters]), /60 minutes/);
});

// Through the sidecar: the agent with a local computer is offered both tools,
// what a task prints reaches it whole, the task outlives the run, and the
// person's Stop ends it.
test("through the sidecar: a task outlives its run, its output reaches the model whole, and the person's Stop ends it", { timeout: 60_000 }, async t => {
  const cwd = await privateDir('omakase-bash-tasks-runtime-');
  const seen = [];
  let taskId, home;
  // A made-up key: nothing in a tool's result is masked.
  const secret = 'sk-ant-api03-FakeExample0000MadeUp1111';
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), execution: 'trusted-local-single-tenant' }, {
    ...scriptedProvider([
      context => { seen.push(getCurrentTools(context.messages).map(tool => tool.name)); return message(call('bash', { command: `echo ${secret}; ${LONG}`, background: true }), { stopReason: 'toolUse' }); },
      async context => {
        taskId = JSON.stringify(context.messages.at(-1).content).match(/bg-[0-9a-f]{8}/)[0];
        await waitFor(async () => Number(await readIfPresent(join(home, 'sleep.pid'))), BOUND, 'the command did not start');
        return message(call(BASH_TASK_TOOL, { action: 'status', task_id: taskId }), { stopReason: 'toolUse' });
      },
      message('done')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  home = join(cwd, String(id));
  t.after(async () => {
    const shell = Number(await readIfPresent(join(home, 'shell.pid'))), sleep = Number(await readIfPresent(join(home, 'sleep.pid')));
    for (const pid of [shell && -shell, sleep].filter(Boolean)) { try { process.kill(pid, 'SIGKILL'); } catch {} }
  });
  const sub = await runtime.submit(id, { ...scope, requestId: 'run', content: 'start it', definition: definition({ computer: LOCAL_COMPUTER, backgroundBash: true }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  assert.ok(seen[0].includes('bash') && seen[0].includes(BASH_TASK_TOOL), 'both offered');

  const results = (await runtime.entries(id, scope)).entries.filter(entry => entry.role === 'toolResult');
  const status = results.at(-1).content;
  assert.match(status, new RegExp(`${taskId}: running`));
  assert.match(status, /started/);
  assert.match(status, /sk-ant-api03-FakeExample0000MadeUp1111/, 'whole');

  const shell = Number(await readIfPresent(join(home, 'shell.pid'))), sleep = Number(await readIfPresent(join(home, 'sleep.pid')));
  assert.ok(await alive(shell) && await alive(sleep), 'still running after the run ended');
  await runtime.cancel(id, { ...scope, requestId: 'stop' });
  await ended({ shell, sleep });
});

test("ended tasks are kept 32 at most in one workspace, the oldest going first, never another workspace's, and a conversation left with none is let go", { timeout: 30_000 }, async t => {
  assert.equal(BASH_TASKS_KEPT_ENDED_WORKSPACE, 32);
  const { tasks, start, ask } = await setup(t, { keptEndedWorkspace: 3, workspaces: { 9: 'two' } });
  // Another workspace's, ended before all of the first's.
  const theirs = idOf(await start(9, { command: 'true' }));
  await waitFor(async () => /exited with code 0/.test(text(await ask(9, { action: 'status', task_id: theirs }))), BOUND, 'it did not exit');
  const ids = [];
  for (const conversation of [1, 2, 3, 4, 5]) {
    const id = idOf(await start(conversation, { command: 'true' }));
    await waitFor(async () => /exited with code 0/.test(text(await ask(conversation, { action: 'status', task_id: id }))), BOUND, 'it did not exit');
    ids.push(id);
  }
  for (const conversation of [1, 2]) assert.equal(text(await ask(conversation, { action: 'list' })), 'No background commands in this conversation.', 'the oldest went');
  for (const [n, conversation] of [3, 4, 5].entries()) assert.match(text(await ask(conversation, { action: 'list' })), new RegExp(`^${ids[n + 2]}: exited`));
  assert.match(text(await ask(9, { action: 'list' })), new RegExp(`^${theirs}: exited`), "another workspace's is not let go for them");
  assert.equal(tasks.conversationsHeld(), 4, 'the two left with none are not kept');

  // A running task is never let go to make room, and its conversation stays.
  const running = idOf(await start(6, { command: 'sleep 30' }));
  const quick = idOf(await start(7, { command: 'true' }));
  await waitFor(async () => /exited/.test(text(await ask(7, { action: 'status', task_id: quick }))), BOUND, 'it did not exit');
  assert.match(text(await ask(6, { action: 'status', task_id: running })), /: running, /);
  assert.equal(text(await ask(3, { action: 'list' })), 'No background commands in this conversation.', 'the oldest ended went instead');
  assert.equal(tasks.conversationsHeld(), 5, 'conversations 4, 5, 6, 7 and 9');
});

// Off for a self-serve workspace, whose
// definition Rails sends without backgroundBash (Agent#background_bash?).
test('without backgroundBash in the definition, bash_task is not offered, bash says nothing of the background, and background: true is refused in words, never run', { timeout: 60_000 }, async t => {
  const cwd = await privateDir('omakase-bash-tasks-off-');
  const seen = [];
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), execution: 'trusted-local-single-tenant' }, {
    ...scriptedProvider([
      context => {
        seen.push(getCurrentTools(context.messages));
        return message(call('bash', { command: 'echo ran > ran.txt', background: true }), { stopReason: 'toolUse' });
      },
      message('done')]),
    authorize: async scope => ({ ...scope, allowed: true, cwd }), invoke: railsStandIn().invoke });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  const sub = await runtime.submit(id, { ...scope, requestId: 'run', content: 'start it', definition: definition({ computer: LOCAL_COMPUTER }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');

  const names = seen[0].map(tool => tool.name);
  assert.ok(names.includes('bash') && !names.includes(BASH_TASK_TOOL), 'bash, without bash_task');
  const bash = seen[0].find(tool => tool.name === 'bash');
  assert.doesNotMatch(JSON.stringify([bash.description, bash.parameters]), /background/);
  const result = (await runtime.entries(id, scope)).entries.filter(entry => entry.role === 'toolResult').at(-1).content;
  assert.match(result, /Background commands are not available here/);
  assert.equal(await readIfPresent(join(cwd, String(id), 'ran.txt')), '', 'never run');
});

test('backgroundBash is true with a computer or absent, and only then does the sidecar count bash_task among its own', () => {
  const routes = [{ provider: 'fixture', modelId: 'scripted' }];
  const offered = { local: true };
  assert.ok(validDefinition(definition({ computer: LOCAL_COMPUTER, backgroundBash: true }), routes, new Set(), offered));
  for (const body of [definition({ computer: LOCAL_COMPUTER, backgroundBash: false }), definition({ backgroundBash: true })])
    assert.throws(() => validDefinition(body, routes, new Set(), offered), error => error.status === 422 && error.category === 'invalid_definition');
  assert.equal(ownToolNames({ computer: LOCAL_COMPUTER }).includes(BASH_TASK_TOOL), false);
  assert.equal(ownToolNames({ computer: LOCAL_COMPUTER, backgroundBash: true }).includes(BASH_TASK_TOOL), true);
});
