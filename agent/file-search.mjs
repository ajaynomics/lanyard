// grep and find on the agent's computer, so a search is a tool call of its own, not
// a bash command (45% of agents' calls were bash, 4% read: live SQLite, 16 Dec).
// Each runs as an argument list, never through a shell, and from an absolute path,
// so neither a pattern nor a path is read as a command or one of find's actions.
// The computer image is Alpine (Dockerfile.agent), whose BusyBox grep has no
// --include or --exclude-dir: find walks, prunes .git and node_modules, and hands
// the files to grep, which both BusyBox and GNU run alike. What either prints on
// stderr, but GNU's binary-file note, makes the call an error, beside what it
// found: never a quiet partial.
import { bool, obj, opt, str } from '@earendil-works/pi-schema';
import { OutputBuffer } from '@earendil-works/chord/output';
import { defineExtension, defineTool } from '@earendil-works/pi-durable';

export const SEARCH_TIMEOUT_SECONDS = 30;
const SKIPPED = ['.git', 'node_modules'];
const SHOWN = Object.freeze({ maxBytes: 50 * 1024, maxLines: 1000, retain: 'head' });
const ERRORS_SHOWN = Object.freeze({ maxBytes: 4096, maxLines: 40, retain: 'head' });

const words = (text, isError) => ({ output: [{ type: 'text', text }], ...(isError ? { isError: true } : {}) });
const prune = SKIPPED.flatMap(name => ['-name', name, '-prune', '-o']);

// Where the search starts: an absolute path, so `-delete` is a name, not an action.
async function base(env, path, context) {
  if (!env) throw new Error('This agent has no computer turned on.');
  const resolved = await env.absolutePath(path || '.', context);
  if (!resolved.ok) throw resolved.error;
  return resolved.value.replace(/(.)\/+$/, '$1');
}

const relative = (from, line) => line.startsWith(`${from}/`) ? line.slice(from.length + 1) : line;

// Runs `command`, keeping the head of stdout and of stderr. Its exit is not the
// verdict: through find, grep's "no match" (1) makes find's exit 1 too.
async function search(env, command, from, { timeoutSeconds, empty }, context) {
  const shown = new OutputBuffer(SHOWN), errors = new OutputBuffer(ERRORS_SHOWN);
  const ran = await env.exec(command, { timeout: timeoutSeconds,
    onOutput: (text, _ctx, info) => (info?.stream === 'stderr' ? errors : shown).push(text) }, context);
  shown.end(); errors.end();
  // GNU grep 3.5+ says a binary file matched on stderr; BusyBox on stdout. It is a find.
  const said = errors.snapshot().text.split('\n').filter(Boolean), binary = /^grep: (.*: binary file matches)$/;
  const found = shown.snapshot(), complaint = said.filter(line => !binary.test(line)).join('\n').trim();
  const lines = [...found.text.split('\n'), ...said.map(line => line.match(binary)?.[1])].filter(Boolean).map(line => relative(from, line));
  const more = found.droppedLines > 0 || found.droppedBytes > 0 ? [`(${found.droppedLines || 'some'} more not shown: narrow the pattern, path or glob)`] : [];
  const body = [...lines, ...more].join('\n');
  if (!ran.ok) {
    const why = ran.error?.code === 'timeout' ? `The search stopped after ${timeoutSeconds} seconds: narrow the path or glob.` :
      `The search could not run: ${ran.error?.message ?? 'unknown error'}`;
    return words([why, body].filter(Boolean).join('\n\n'), true);
  }
  if (complaint || ![0, 1].includes(ran.value.exitCode))
    return words([body, complaint || `The search ended with exit ${ran.value.exitCode}.`].filter(Boolean).join('\n\n'), true);
  return words(body || empty);
}

// A shell glob, matched against a whole name: * and ? only, the rest literal. One pass, going back
// only to the last * on a miss, so at most name × glob steps: a RegExp of *a*a*a… backtracked for
// seconds on a long name, holding the event loop every conversation shares.
function globMatches(glob, name) {
  let g = 0, n = 0, star = -1, resume = 0;
  while (n < name.length) {
    if (glob[g] === '*') { star = g++; resume = n; }
    else if (g < glob.length && (glob[g] === '?' || glob[g] === name[n])) { g++; n++; }
    else if (star >= 0) { g = star + 1; n = ++resume; }
    else return false;
  }
  while (glob[g] === '*') g++;
  return g === glob.length;
}

export function fileSearch({ timeoutSeconds = SEARCH_TIMEOUT_SECONDS } = {}) {
  const grep = defineTool({
    name: 'grep',
    description: 'Search the contents of files on your computer for a pattern (an extended regular expression, or exact text with literal). ' +
      'Returns path:line:text for each matching line, below the path you give (your folder by default), never in .git or node_modules. ' +
      `Stops after ${timeoutSeconds} seconds; shows the first 1,000 lines.`,
    parameters: obj({
      pattern: str({ description: 'What to look for' }),
      path: opt(str({ description: 'A folder or file to search; your folder when left out' })),
      glob: opt(str({ description: 'Only files whose names match, such as *.rb' })),
      ignoreCase: opt(bool({ description: 'Match regardless of case' })),
      literal: opt(bool({ description: 'Treat the pattern as exact text, not a regular expression' }))
    }),
    replay: 'safe',
    async execute(args, api, context) {
      const from = await base(api.env, args.path, context);
      const flags = ['-n', '-H', ...(args.ignoreCase ? ['-i'] : []), args.literal ? '-F' : '-E'];
      const command = ['find', from, ...prune, '-type', 'f', ...(args.glob ? ['-name', args.glob] : []),
        '-exec', 'grep', ...flags, '-e', args.pattern, '{}', '+'];
      return search(api.env, command, from, { timeoutSeconds, empty: 'No matches' }, context);
    }
  });

  const find = defineTool({
    name: 'find',
    description: 'Find files on your computer by name, below the path you give (your folder by default), never in .git or node_modules. ' +
      'The pattern is a shell glob matched against each file\'s name, such as *.pdf or report-??.md. Shows the first 1,000.',
    parameters: obj({
      pattern: str({ description: 'A glob for the file names, such as *.pdf' }),
      path: opt(str({ description: 'A folder to search; your folder when left out' }))
    }),
    replay: 'safe',
    async execute(args, api, context) {
      const env = api.env, from = await base(env, args.path, context);
      // A remote computer lists its own files at once; an older one, or this machine, says not_supported.
      const listed = env?.listFiles ? await env.listFiles(from, { hidden: true, gitignore: false, exclude: ['node_modules'],
        timeoutMs: timeoutSeconds * 1000 }, context) : undefined;
      if (listed && !listed.ok && listed.error?.code !== 'not_supported') return words(`The search could not run: ${listed.error.message}`, true);
      if (!listed?.ok) {
        return search(env, ['find', from, ...prune, '-type', 'f', '-name', args.pattern, '-print'], from,
          { timeoutSeconds, empty: 'No files found' }, context);
      }
      const paths = listed.value.entries.filter(entry => entry.kind === 'file' && globMatches(args.pattern, entry.path.split('/').pop()))
        .map(entry => entry.path);
      const shown = paths.slice(0, SHOWN.maxLines);
      const more = paths.length > shown.length || listed.value.truncated
        ? [`(${paths.length > shown.length ? paths.length - shown.length : 'some'} more not shown: narrow the pattern or path)`] : [];
      return words([...shown, ...more].join('\n') || 'No files found');
    }
  });

  return defineExtension({ name: 'omakase.file-search', tools: [grep, find] });
}
