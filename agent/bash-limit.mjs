// How long one `bash` call may run. Pi Durable's bash has no default timeout,
// so a model that gives none can leave a command running for hours: a
// recursive grep over a home folder once ran for nearly two hours before
// someone killed it by hand. Every call now gets a limit, the default unless
// the model asks for its own, and never more than the cap.
//
// At the limit the computer's environment kills the command's whole process
// group, not just its shell: each command starts in a session of its own,
// locally (Pi Durable's NodeExecutionEnv, `detached`) and on a Sprite or over
// SSH (the pi-env daemon, which kills the group with SIGKILL). So a pipeline
// and what it sent to the background end with it.
import { num, obj, opt, str } from '@earendil-works/pi-schema';
import { boundOutput } from '@earendil-works/chord/output';
import { defineExtension, hook, ToolTask, wrapTool } from '@earendil-works/pi-durable';

// Direct bash's own retained-tail cap (DEFAULT_MAX_BYTES and DEFAULT_MAX_LINES
// in pi-durable/dist/truncate.js:11-12, not exported by @earendil-works/pi-durable).
const BASH_OUTPUT_LIMITS = Object.freeze({ maxBytes: 50 * 1024, maxLines: 2000, retain: 'tail' });

export const BASH_DEFAULT_TIMEOUT_SECONDS = 600;
// The cap is the default: longer work goes to a background helper, whose bash
// has the same cap (subagent.mjs helperExtensions), or runs under nohup and is checked
// (an agent, not a helper, may also run it with background: true, bash-tasks.mjs);
// the run's quiet limit is 12 min (Conversation::QUIET_LIMIT).
export const BASH_TIMEOUT_CAP_SECONDS = 600;

// A longer timeout is cut to the cap rather than refused: a refusal costs the
// model a turn, and one that retries without a timeout gets less time, not more.
// What is not a positive number is left for the tool to refuse.
export function bashTimeout(requested, defaultSeconds) {
  if (requested === undefined) return defaultSeconds;
  return typeof requested === 'number' && requested > BASH_TIMEOUT_CAP_SECONDS ? BASH_TIMEOUT_CAP_SECONDS : requested;
}

export function duration(seconds) {
  if (seconds >= 60 && seconds % 60 === 0) return `${seconds / 60} minutes`;
  return `${seconds} ${seconds === 1 ? 'second' : 'seconds'}`;
}

const limitsSaid = defaultSeconds => `Commands stop after ${duration(defaultSeconds)} unless given a timeout in seconds, ` +
  `which may be at most ${duration(BASH_TIMEOUT_CAP_SECONDS)}; at the limit everything the command started is ended.`;

// The `bash` of Pi Durable's coding tools, with its limit. `defaultSeconds`
// is the install's (limits.bashTimeoutMs), at most the cap.
export function bashLimit({ defaultSeconds = BASH_DEFAULT_TIMEOUT_SECONDS } = {}) {
  return defineExtension({ name: 'omakase.bash-limit', wraps: [wrapTool({ name: 'bash' }, bash => ({
    ...bash,
    description: `${bash.description.replace(/ ?Optionally provide a timeout in seconds\.$/, '')} ${limitsSaid(defaultSeconds)}`,
    parameters: obj({
      command: str({ description: 'Bash command to execute' }),
      timeout: opt(num({ description: `Timeout in seconds (optional; default ${defaultSeconds}, at most ${BASH_TIMEOUT_CAP_SECONDS})` })),
      // Shown to the person in place of the command (Rails' call_title); the shell never sees it.
      summary: opt(str({ description: 'What the command is for, in 2 to 6 words for the person watching, e.g. "Check git status" (optional)' }))
    }, { open: true }),
    async execute({ summary: _summary, background, ...args }, api, context) {
      // Where background commands are on, bash-tasks.mjs takes this first; here, it is not run at all.
      if (background === true) return { isError: true, diagnostics: [{ severity: 'error', code: 'refused',
        message: 'Background commands are not available here. Run it without background, or with nohup and & and check on it.' }] };
      const timeout = bashTimeout(args.timeout, defaultSeconds);
      try {
        return await bash.execute({ ...args, timeout }, api, context);
      } catch (error) {
        // Pi Durable throws this text for its timeout and nothing else.
        if (error?.message !== `Command timed out after ${timeout} seconds`) throw error;
        const retained = api.retainedOutput?.().text;
        // Never a silent end: plain words, and the way to run longer work. No
        // output here: the result keeps what the command printed so far.
        const result = { isError: true, diagnostics: [{ severity: 'error', code: 'timeout',
          message: `bash timed out after ${duration(timeout)}. Run long commands in the background: if you have helpers, ` +
            'start one with subagent, background: true, in a call of its own. Its commands have the same limit, so it splits the work ' +
            'or runs it with nohup and &. Its answer comes back to you as a message, so you need not check on it. ' +
            'Without helpers, use nohup and & and check on them.' }] };
        return retained ? { ...result, details: { timedOutOutput: retained } } : result;
      }
    }
  }))], hooks: [hook(ToolTask, {
    // Nested calls (codemode) drop result.output in nestedResult(), so carry the
    // retained tail on the timeout diagnostic while keeping the call rejecting.
    afterTool: async (call, result) => {
      if (call.name !== 'bash' || !result.details || !Object.hasOwn(result.details, 'timedOutOutput')) return undefined;
      const { timedOutOutput: raw, ...rest } = result.details;
      const details = Object.keys(rest).length ? rest : undefined;
      if (!call.parent || !result.isError || !raw) return { ...result, details };
      const index = (result.diagnostics ?? []).findIndex(d => d.severity === 'error' && d.code === 'timeout');
      if (index < 0) return { ...result, details };
      const { text } = boundOutput(raw, BASH_OUTPUT_LIMITS);
      if (!text) return { ...result, details };
      const diagnostics = result.diagnostics.map((d, i) => i === index ? { ...d, message: `${d.message}\n\n${text}` } : d);
      return { ...result, details, diagnostics };
    }
  })] });
}
