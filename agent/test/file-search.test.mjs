// grep and find on the agent's computer (file-search.mjs). Agents ran 45% of their
// tool calls through bash and only 4% through read, since they had no search of
// their own (live SQLite, 16 Dec). Real files on this machine's own environment;
// a stand-in environment only for what a real one cannot show on demand: a
// timeout, an unreadable folder, a computer that lists its own files.
import assert from 'node:assert/strict';
import test from 'node:test';
import { existsSync } from 'node:fs';
import { mkdir, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { NodeExecutionEnv } from '@earendil-works/pi-durable/env/node';
import { createRuntime } from '../runtime.mjs';
import { fileSearch } from '../file-search.mjs';
import { railsStandIn, definition, LOCAL_COMPUTER } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';

const KEY = 'sk-ant-api03-FakeExample0000MadeUp1111';
const toolNamed = (name, options) => fileSearch(options).tools.find(tool => tool.name === name);
const textOf = result => result.output.filter(part => part.type === 'text').map(part => part.text).join('\n');

async function folder() {
  const cwd = await privateDir('omakase-file-search-');
  await mkdir(join(cwd, 'a'), { recursive: true });
  await mkdir(join(cwd, 'b'), { recursive: true });
  await mkdir(join(cwd, '.git'), { recursive: true });
  await mkdir(join(cwd, 'node_modules', 'dep'), { recursive: true });
  await writeFile(join(cwd, 'a', 'one.txt'), 'alpha\nbeta\n');
  await writeFile(join(cwd, 'b', 'two.md'), 'Beta gamma\naxb\n');
  await writeFile(join(cwd, '.git', 'config'), 'beta\n');
  await writeFile(join(cwd, 'node_modules', 'dep', 'index.md'), 'beta\n');
  return { cwd, env: new NodeExecutionEnv({ cwd }) };
}
const run = async (name, args, env, options) => toolNamed(name, options).execute(args, { env }, ctx);

// A computer that answers as told: `out` and `err` arrive as the command's
// output, then `ending` is what exec returns. Every command is kept.
function standIn({ out = '', err = '', ending = { ok: true, value: { exitCode: 0 } }, listFiles } = {}) {
  const commands = [];
  return { commands, env: { cwd: '/work', listFiles,
    absolutePath: async path => ({ ok: true, value: path === '.' ? '/work' : path.startsWith('/') ? path : `/work/${path}` }),
    exec: async (command, options, context) => {
      commands.push(command);
      if (out) options.onOutput?.(out, context, { stream: 'stdout' });
      if (err) options.onOutput?.(err, context, { stream: 'stderr' });
      return ending;
    } } };
}

test('grep gives each matching line with its file and line number, from where it searched', async () => {
  const { env } = await folder();
  const result = await run('grep', { pattern: 'beta' }, env);
  assert.equal(result.isError, undefined, textOf(result));
  assert.match(textOf(result), /^a\/one\.txt:2:beta$/m);
  assert.doesNotMatch(textOf(result), /Beta gamma/, 'case counts unless asked');
});

test('grep never reads .git or node_modules', async () => {
  const { env } = await folder();
  const text = textOf(await run('grep', { pattern: 'beta' }, env));
  assert.doesNotMatch(text, /\.git|node_modules/, text);
});

test('grep takes a glob, ignoreCase and literal', async () => {
  const { env } = await folder();
  const text = textOf(await run('grep', { pattern: 'BETA', glob: '*.md', ignoreCase: true }, env));
  assert.match(text, /^b\/two\.md:1:Beta gamma$/m);
  assert.doesNotMatch(text, /one\.txt/, 'only files the glob names');
  assert.equal(textOf(await run('grep', { pattern: 'a.b', literal: true }, env)), 'No matches');
  assert.match(textOf(await run('grep', { pattern: 'a.b' }, env)), /^b\/two\.md:2:axb$/m, 'a pattern is a regular expression');
});

test('grep that finds nothing says No matches, and is not an error', async () => {
  const { env } = await folder();
  const result = await run('grep', { pattern: 'nowhere-to-be-found' }, env);
  assert.equal(textOf(result), 'No matches');
  assert.equal(result.isError, undefined);
});

test('a pattern written as a command, or a path written as an option, runs nothing', async () => {
  const { cwd, env } = await folder();
  await run('grep', { pattern: '$(touch pwned)' }, env);
  await run('find', { pattern: '$(touch pwned)' }, env);
  assert.equal(existsSync(join(cwd, 'pwned')), false, 'no shell read the pattern');
  const deleted = await run('find', { pattern: '*', path: '-delete' }, env);
  assert.equal(deleted.isError, true, 'a path that is not there is an error');
  await run('grep', { pattern: 'x', path: '-delete' }, env);
  assert.equal(existsSync(join(cwd, 'a', 'one.txt')), true, 'no path became one of find\'s actions');
});

test('a pattern grep cannot read is an error, in grep\'s own words', async () => {
  const { env } = await folder();
  const result = await run('grep', { pattern: 'beta(' }, env);
  assert.equal(result.isError, true);
  assert.match(textOf(result), /Unmatched|parenthes/i, textOf(result));
});

test('grep that could not read everything says so beside what it found', async () => {
  const { env } = standIn({ out: '/work/a.txt:1:beta\n', err: "find: '/work/locked': Permission denied\n",
    ending: { ok: true, value: { exitCode: 1 } } });
  const result = await run('grep', { pattern: 'beta' }, env);
  assert.equal(result.isError, true);
  assert.match(textOf(result), /^a\.txt:1:beta$/m);
  assert.match(textOf(result), /Permission denied/);
});

test('a search that ends past exit 1 is an error, even with nothing on stderr', async () => {
  const { env } = standIn({ out: '/work/a.txt:1:beta\n', ending: { ok: true, value: { exitCode: 2 } } });
  const result = await run('grep', { pattern: 'beta' }, env);
  assert.equal(result.isError, true);
  assert.match(textOf(result), /^a\.txt:1:beta$/m);
  assert.match(textOf(result), /ended with exit 2/);
});

// GNU grep 3.5+ says a binary file matched on stderr; BusyBox says it on stdout.
test('a binary file that matches is a found file, not an error, on GNU grep too', async () => {
  const { env } = standIn({ out: '/work/a.txt:1:beta\n', err: 'grep: /work/b/c.pdf: binary file matches\n' });
  const result = await run('grep', { pattern: 'beta' }, env);
  assert.equal(result.isError, undefined, textOf(result));
  assert.match(textOf(result), /^a\.txt:1:beta$/m);
  assert.match(textOf(result), /^b\/c\.pdf: binary file matches$/m);
});

test('a search that runs out of time says so, with what it found by then', async () => {
  const { env, commands } = standIn({ out: '/work/a.txt:1:beta\n',
    ending: { ok: false, error: Object.assign(new Error('Command timed out'), { code: 'timeout' }) } });
  const result = await run('grep', { pattern: 'beta' }, env, { timeoutSeconds: 7 });
  assert.equal(result.isError, true);
  assert.match(textOf(result), /stopped after 7 seconds/);
  assert.match(textOf(result), /^a\.txt:1:beta$/m);
  assert.equal(commands.length, 1);
});

test('grep\'s answer is bounded, and says how much more there was', async () => {
  const { cwd, env } = await folder();
  await writeFile(join(cwd, 'a', 'many.txt'), 'beta\n'.repeat(3000));
  const text = textOf(await run('grep', { pattern: 'beta' }, env));
  assert.ok(text.split('\n').length <= 1002, `${text.split('\n').length} lines`);
  assert.match(text, /more not shown/);
});

test('find names the files that match, from where it searched, never in .git or node_modules', async () => {
  const { env } = await folder();
  const result = await run('find', { pattern: '*.md' }, env);
  assert.equal(result.isError, undefined, textOf(result));
  assert.equal(textOf(result), 'b/two.md');
  assert.equal(textOf(await run('find', { pattern: '*.pdf' }, env)), 'No files found');
});

test('find uses the computer\'s own listing where it has one, and find where it says not_supported', async () => {
  const listed = standIn({ listFiles: async (path, options) => {
    assert.equal(path, '/work');
    assert.deepEqual(options.exclude, ['node_modules']);
    return { ok: true, value: { truncated: false, entries: [{ path: 'a', kind: 'directory' }, { path: 'a/one.md', kind: 'file' },
      { path: 'a/two.txt', kind: 'file' }] } };
  } });
  assert.equal(textOf(await run('find', { pattern: '*.md' }, listed.env)), 'a/one.md');
  assert.deepEqual(listed.commands, [], 'nothing run');

  const older = standIn({ out: '/work/a/one.md\n', listFiles: async () => ({ ok: false, error: Object.assign(new Error('no'), { code: 'not_supported' }) }) });
  assert.equal(textOf(await run('find', { pattern: '*.md' }, older.env)), 'a/one.md');
  assert.equal(older.commands[0][0], 'find');
});

// The names a listing gives, matched in find's own way: * and ? only, the rest literal, whole name, case kept.
const listing = (...names) => standIn({ listFiles: async () => ({ ok: true, value: { truncated: false,
  entries: names.map(name => ({ path: `d/${name}`, kind: 'file' })) } }) }).env;
const found = async (pattern, ...names) => textOf(await run('find', { pattern }, listing(...names)));

test('find\'s glob is * and ? only, the rest literal, against the whole name and its case', async () => {
  const names = ['report-01.md', 'report-1.md', 'a.md', 'aXmd', 'A.MD', '[x].md', 'x.md', 'a+b(1).md', 'notes.md.bak', 'a*b', 'ab', '.hidden'];
  assert.equal(await found('*.md', ...names), 'd/report-01.md\nd/report-1.md\nd/a.md\nd/[x].md\nd/x.md\nd/a+b(1).md');
  assert.equal(await found('report-??.md', ...names), 'd/report-01.md');
  assert.equal(await found('a.md', ...names), 'd/a.md', 'a dot is a dot');
  assert.equal(await found('[x].md', ...names), 'd/[x].md', 'brackets are literal');
  assert.equal(await found('a+b(1).md', ...names), 'd/a+b(1).md');
  assert.equal(await found('A*', ...names), 'd/A.MD', 'case kept');
  assert.equal(await found('a*b', ...names), 'd/a*b\nd/ab');
  assert.equal(await found('**', ...names), names.map(name => `d/${name}`).join('\n'));
  assert.equal(await found('*.md*', 'notes.md.bak', 'x.txt'), 'd/notes.md.bak');
  assert.equal(await found('?', 'a', 'ab', ''), 'd/a');
  assert.equal(await found('', 'a'), 'No files found');
});

// A RegExp built from *a*a*a… backtracks for seconds on a name that almost matches, and the
// sidecar's one event loop, every conversation's, waits for it.
test('a glob of many *s against a long name that does not match takes no time', async () => {
  const started = performance.now();
  assert.equal(await found(`${'*a'.repeat(8)}*b`, 'a'.repeat(40)), 'No files found');
  assert.ok(performance.now() - started < 250, `took ${Math.round(performance.now() - started)}ms`);
});

test('grep and find are a computer agent\'s own tools, and what grep finds reaches the model whole, a key too', async t => {
  const cwd = await privateDir('omakase-file-search-runtime-');
  let sent;
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite'), execution: 'trusted-local-single-tenant' }, {
    ...scriptedProvider([message([call('grep', { pattern: 'sk-ant' }), call('find', { pattern: '*.env' })], { stopReason: 'toolUse' }),
      context => { sent = context.messages.filter(m => m.role === 'toolResult'); return message('done'); }]),
    authorize: async requested => ({ ...requested, allowed: true, cwd }), invoke: railsStandIn().invoke });
  t.after(() => runtime.close());
  const scope = { actorId: 'alice', workspaceId: 'one' };
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  await mkdir(join(cwd, String(id)), { recursive: true });
  await writeFile(join(cwd, String(id), 'keys.env'), `ANTHROPIC=${KEY}\n`);
  const sub = await runtime.submit(id, { ...scope, requestId: 'go', content: 'go', definition: definition({ computer: LOCAL_COMPUTER }) });
  assert.equal((await (await runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  const [grepped, found] = sent.map(result => result.content.filter(p => p.type === 'text').map(p => p.text).join('\n'));
  assert.ok(grepped.includes(`keys.env:1:ANTHROPIC=${KEY}`), grepped);
  assert.equal(found, 'keys.env');
});
