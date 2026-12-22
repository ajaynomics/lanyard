// Background commands: `bash` with `background: true` starts the command and
// returns at once with a task id; `bash_task` lists this conversation's, shows
// one's state and the end of its output, or stops it. No second job engine:
// the command runs through the same computer environment as any bash call
// (api.env.exec), whose abort and timeout end the command's whole process
// group, locally and on a Sprite or over SSH (bash-limit.mjs says how).
//
// What keeps it safe:
// - A task is its conversation's alone. Another conversation asking for it,
//   to read or to stop, is told no such task, as for one that never was.
// - It ends at its limit (BASH_TASK_SECONDS at most), at the person's Stop or
//   Rails' end of a stalled run (both runtime.mjs `cancel`), and when the
//   sidecar closes (`stop`, `close`). Ended, at most BASH_TASKS_KEPT_ENDED per
//   conversation and BASH_TASKS_KEPT_ENDED_WORKSPACE per workspace are kept to be read.
// - Its output keeps only the last BASH_TASK_OUTPUT_CHARS, from a whole line.
//   One line longer than that is cut where the bound falls.
//   It reaches the model as any tool result does, whole. At most
//   BASH_TASKS_PER_CONVERSATION run in one conversation and
//   BASH_TASKS_PER_WORKSPACE in one workspace. Every bound is a conversation's
//   or a workspace's, never the sidecar's: one workspace can neither hold back
//   another's commands nor push out what another's printed.
//   A conversation whose workspace can't be read starts nothing.
// - Only where Rails asks (the definition's backgroundBash, which a self-serve
//   workspace's never has: Agent#background_bash?); elsewhere bash says
//   nothing of it and refuses background: true (bash-limit.mjs).
// - Both tools' schemas are fixed text: nothing in them changes per call.
// - A helper has neither (subagent.mjs helperExtensions): its tasks would
//   outlive the call that owns it.
//
// It lives in the sidecar's memory: a sidecar that crashes forgets it, and the
// computer's own end of the command decides what happens to it then.
import { randomUUID } from 'node:crypto';
import { BACKGROUND_CONTEXT, withCancel } from '@earendil-works/chord/context';
import { defineExtension, defineTool, wrapTool } from '@earendil-works/pi-durable';
import { duration } from './bash-limit.mjs';

export const BASH_TASKS_EXTENSION = 'omakase.bash-tasks';
export const BASH_TASK_TOOL = 'bash_task';
export const BASH_TASK_SECONDS = 3600;
export const BASH_TASKS_PER_CONVERSATION = 4;
export const BASH_TASKS_PER_WORKSPACE = 8;
export const BASH_TASK_OUTPUT_CHARS = 32 * 1024;
// Ended tasks kept to be read, in one conversation and in one workspace; the
// oldest ended goes first. A conversation left with none is let go.
export const BASH_TASKS_KEPT_ENDED = 8;
export const BASH_TASKS_KEPT_ENDED_WORKSPACE = 32;
// How long a stop waits for its command to end before saying it is ending.
const STOP_WAIT_MS = 5000;
const SHOWN_COMMAND = 120;

// The background hour said as an hour: bash's own description says its cap in
// minutes, and never 60 of them (bash-limit.test.mjs).
const span = seconds => seconds === 3600 ? 'an hour' : duration(seconds);

const STATES = { exited: 'exited', killed: 'stopped', timed_out: 'timed out', failed: 'failed to run' };

// `workspaceOf(conversationId)`: the workspace the conversation is in (its App scope), or nothing.
export function bashTasks({ workspaceOf, seconds = BASH_TASK_SECONDS, perConversation = BASH_TASKS_PER_CONVERSATION,
  perWorkspace = BASH_TASKS_PER_WORKSPACE, outputChars = BASH_TASK_OUTPUT_CHARS, keptEnded = BASH_TASKS_KEPT_ENDED,
  keptEndedWorkspace = BASH_TASKS_KEPT_ENDED_WORKSPACE,
  now = Date.now, stopWaitMs = STOP_WAIT_MS } = {}) {
  // conversationId → (task id → task). Only the caller's own map is ever read.
  const byConversation = new Map();
  // Every ended task still kept, oldest ended first.
  const endedInOrder = new Set();
  let closed = false;
  const runLonger = `Or run it again with background: true, for up to ${span(seconds)}, and check on it with ${BASH_TASK_TOOL}.`;
  const tasksOf = conversationId => byConversation.get(String(conversationId)) ?? new Map();
  const running = tasks => [...tasks.values()].filter(task => task.state === 'running');
  const runningIn = workspace => [...byConversation.values()].reduce((count, tasks) =>
    count + running(tasks).filter(task => task.workspace === workspace).length, 0);

  const append = (task, text) => {
    task.output += text;
    if (task.output.length <= outputChars) return;
    // From a whole line, so the mask never sees a secret cut in half.
    const cut = task.output.length - outputChars;
    const line = task.output.indexOf('\n', cut);
    const from = line >= 0 && line < task.output.length - 1 ? line + 1 : cut;
    task.dropped += from;
    task.output = task.output.slice(from);
  };

  const drop = task => {
    endedInOrder.delete(task);
    const tasks = byConversation.get(task.conversationId);
    tasks?.delete(task.id);
    if (tasks?.size === 0) byConversation.delete(task.conversationId);
  };
  const keepNewest = (ended, kept) => { for (const task of ended.slice(0, Math.max(0, ended.length - kept))) drop(task); };
  const forget = ({ conversationId, workspace }) => {
    keepNewest([...endedInOrder].filter(task => task.conversationId === conversationId), keptEnded);
    keepNewest([...endedInOrder].filter(task => task.workspace === workspace), keptEndedWorkspace);
  };

  const settle = (task, outcome) => {
    if (task.state !== 'running') return;
    Object.assign(task, outcome, { endedAt: now() });
    endedInOrder.add(task);
    forget(task);
  };

  async function start(env, conversationId, { command, timeout }) {
    if (closed) return refusal('This server is shutting down. Run it again in a moment.');
    if (!env) return refusal('There is no computer to run it on.');
    if (typeof command !== 'string' || !command.trim()) return refusal('Give the command to run.');
    if (timeout !== undefined && !(typeof timeout === 'number' && Number.isFinite(timeout) && timeout > 0))
      return refusal('Invalid timeout: must be a positive number of seconds.');
    const workspace = await workspaceOf(conversationId);
    if (typeof workspace !== 'string' || !workspace) return refusal("This conversation's workspace could not be read, so nothing was started. Try again in a moment.");
    // From here to the task's place in its map, nothing waits: two starts never both take the last place.
    if (closed) return refusal('This server is shutting down. Run it again in a moment.');
    const key = String(conversationId);
    const tasks = byConversation.get(key) ?? new Map();
    if (running(tasks).length >= perConversation)
      return refusal(`${perConversation} background commands are already running here. Wait for one to end, or stop one with ${BASH_TASK_TOOL}.`);
    if (runningIn(workspace) >= perWorkspace)
      return refusal(`${perWorkspace} background commands are already running in this workspace. Wait for one to end, or stop one with ${BASH_TASK_TOOL}.`);
    byConversation.set(key, tasks);
    const limit = Math.min(timeout ?? seconds, seconds);
    // Only what is shown of the command is kept.
    const shown = command.length > SHOWN_COMMAND ? `${command.slice(0, SHOWN_COMMAND)}…` : command;
    const task = { id: `bg-${randomUUID().slice(0, 8)}`, conversationId: key, workspace, command: shown, limit, startedAt: now(),
      state: 'running', output: '', dropped: 0 };
    const { context, cancel } = withCancel(BACKGROUND_CONTEXT);
    task.cancel = cancel;
    tasks.set(task.id, task);
    task.ended = Promise.resolve()
      .then(() => env.exec(command, { timeout: limit, onOutput: text => append(task, text) }, context))
      .then(result => {
        if (result.ok) settle(task, { state: 'exited', exitCode: result.value.exitCode });
        else settle(task, { state: result.error.code === 'timeout' ? 'timed_out' : result.error.code === 'aborted' ? 'killed' : 'failed',
          ...(['timeout', 'aborted'].includes(result.error.code) ? {} : { error: result.error.message }) });
      }, error => settle(task, { state: 'failed', error: error?.message ?? String(error) }));
    const text = `Started in the background as ${task.id}; it stops after ${span(limit)}. ` +
      `Check on it with ${BASH_TASK_TOOL} (action "status", task_id "${task.id}"), or stop it with action "kill".`;
    return { output: [{ type: 'text', text }], structuredOutput: { output: text, truncated: false, exitCode: 0, taskId: task.id } };
  }

  // Stops the task and waits a little for it to end.
  async function stopTask(task) {
    if (task.state !== 'running') return;
    task.stopping = true;
    task.cancel(new Error('stopped'));
    let timer;
    await Promise.race([task.ended, new Promise(resolve => { timer = setTimeout(resolve, stopWaitMs); })]);
    clearTimeout(timer);
  }

  const elapsed = task => duration(Math.max(0, Math.round(((task.endedAt ?? now()) - task.startedAt) / 1000)));
  const stateOf = task => task.state === 'running' ? (task.stopping ? 'stopping' : 'running') :
    task.state === 'exited' ? `exited with code ${task.exitCode}` : STATES[task.state];
  const line = task => `${task.id}: ${stateOf(task)}, ${elapsed(task)}: ${task.command}`;
  const report = task => {
    const head = `${line(task)}${task.error ? `\nError: ${task.error}` : ''}`;
    const dropped = task.dropped ? `[${task.dropped} earlier characters not kept]\n` : '';
    return `${head}\n\n${task.output ? `${dropped}${task.output}` : '(no output yet)'}`;
  };

  const tool = defineTool({
    name: BASH_TASK_TOOL,
    description: 'Check on or stop the commands you started with bash and background: true in this conversation. ' +
      '"list" shows them all; "status" shows one\'s state and the end of its output; "kill" stops it and everything it started.',
    parameters: { type: 'object', additionalProperties: false, required: ['action'], properties: {
      action: { type: 'string', enum: ['list', 'status', 'kill'], description: 'list, status or kill' },
      task_id: { type: 'string', description: 'The task id bash gave, for status and kill' } } },
    async execute({ action, task_id: id }, api) {
      const tasks = tasksOf(api.conversationId);
      if (action === 'list') {
        const text = tasks.size ? [...tasks.values()].map(line).join('\n') : 'No background commands in this conversation.';
        return { output: [{ type: 'text', text }] };
      }
      if (!['status', 'kill'].includes(action)) return refusal('action must be list, status or kill.');
      const task = typeof id === 'string' ? tasks.get(id) : undefined;
      if (!task) return refusal(typeof id === 'string' ? `No background command ${id} in this conversation.` : 'Give the task_id bash gave.');
      if (action === 'kill') await stopTask(task);
      return { output: [{ type: 'text', text: report(task) }] };
    }
  });

  const extension = defineExtension({ name: BASH_TASKS_EXTENSION, tools: [tool], wraps: [wrapTool({ name: 'bash' }, bash => ({
    ...bash,
    description: `${bash.description} With background: true it returns at once with a task id and runs for up to ` +
      `${span(seconds)}; check on it or stop it with ${BASH_TASK_TOOL}. At most ${perConversation} run at once.`,
    parameters: { ...bash.parameters, properties: { ...bash.parameters.properties,
      background: { type: 'boolean', description: `Run it in the background and return at once with a task id (optional; for long work, up to ${span(seconds)})` } } },
    async execute({ background, ...args }, api, context) {
      if (background === true) return start(api.env, api.conversationId, args);
      const result = await bash.execute(args, api, context);
      // Timed out (bash-limit.mjs): the way to run it longer, which a helper, without these tools, is not told.
      const diagnostics = result?.diagnostics?.map(d => d.severity === 'error' && d.code === 'timeout' ? { ...d, message: `${d.message} ${runLonger}` } : d);
      return diagnostics?.some((d, i) => d !== result.diagnostics[i]) ? { ...result, diagnostics } : result;
    }
  }))] });

  // Every task of these conversations ends: a person's Stop, or Rails ending a stalled run.
  async function stop(conversationIds) {
    await Promise.all(conversationIds.flatMap(id => running(tasksOf(id)).map(stopTask)));
  }
  async function close() {
    closed = true;
    await Promise.all([...byConversation.values()].flatMap(tasks => running(tasks).map(stopTask)));
  }
  // How many conversations it holds tasks for, running or kept.
  const conversationsHeld = () => byConversation.size;
  // Whether any of these conversations has a task still running (runtime.stopComputer).
  const busy = conversationIds => [...conversationIds].some(id => running(tasksOf(id)).length > 0);
  return { extension, stop, close, conversationsHeld, busy };
}

function refusal(message) {
  return { isError: true, diagnostics: [{ severity: 'error', code: 'refused', message }] };
}
