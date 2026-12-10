// Fixes applied to installed packages, after every `npm ci` (Dockerfile,
// bin/agent, bin/agent-test). Each is a literal replacement in one file: it
// applies once, is left alone when already applied, and fails the install
// when its text is gone, so an upgraded package that moved the code stops the
// build rather than shipping without the fix. test/tool-calls.test.mjs checks
// the fix itself.
import { createHash } from 'node:crypto';
import { readFileSync, realpathSync, statSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

// pi-durable 1.5.1 fixed earendil-works/pi#11892 upstream (a scheduling pass
// now takes its pending set before it plans), which three patches here applied
// until then; test/tool-calls.test.mjs still checks it.
//
// Code mode's images. A script gets a schema-less tool's text and nothing of
// its images (codemode.js outcomeOf and textOf), and `image()` needs the
// image block it never got: a screenshot from `desktop` or `visit_website`
// in a script never reached the model. Each image such a call returns is
// kept, by call, and the last SHOWN_TOOL_IMAGES follow the script's output,
// as `image()`'s do (saved to a file, its path beside it); the model is told
// how many earlier ones were left out. What the script sees is unchanged, so
// a script started before the patch replays the same. Kept from each call's
// stored result, so a script resumed after a restart shows the same images.
// test/codemode-results.test.mjs checks it.
const CODEMODE = 'node_modules/@earendil-works/pi-durable/dist/codemode/codemode.js';
export const PATCHES = [{
  name: 'pi-durable codemode: a call keeps the images of each schema-less tool the script called',
  file: CODEMODE,
  before: `    generatedImages = 0;\n`,
  after: `    generatedImages = 0;\n    /** Images schema-less tools returned, by VM call ID (patched by agent/patches.mjs). */\n    toolImages = new Map();\n`
}, {
  name: 'pi-durable codemode: each schema-less call\'s images are kept',
  file: CODEMODE,
  before: `        const outcome = outcomeOf(call.name, structured, result);\n`,
  after: `        const outcome = outcomeOf(call.name, structured, result);\n        if (!structured)\n            this.toolImages.set(call.id, imagesOf(result.structuredOutput));\n`
}, {
  name: 'pi-durable codemode: the last images follow the script\'s output',
  file: CODEMODE,
  before: `        const formatted = await formatResult(result, {`,
  after: `        const formatted = await formatResult(withToolImages(result, this.toolImages), {`
}, {
  name: 'pi-durable codemode: images of a tool\'s output, and the output with them',
  file: CODEMODE,
  before: `function errorResult(message) {`,
  after: `/** Images a script's tool calls returned that the model sees (patched by agent/patches.mjs). */
const SHOWN_TOOL_IMAGES = 3;
/** The image blocks of a schema-less tool's collapsed output: one image, or an array of text and image blocks. */
function imagesOf(value) {
    return (Array.isArray(value) ? value : [value]).filter((item) => typeof item === "object" && item !== null && item.type === "image" && typeof item.data === "string");
}
/** The script's output, then the last images its tool calls returned, in call order, and how many were left out. */
function withToolImages(result, toolImages) {
    const images = [...toolImages.entries()].sort(([a], [b]) => a - b).flatMap(([, list]) => list);
    if (images.length === 0)
        return result;
    const left = images.length - SHOWN_TOOL_IMAGES;
    const note = left <= 0 ? [] : [{
            type: "text",
            text: \`\${left} earlier \${left === 1 ? "image from the script's tool calls is" : "images from the script's tool calls are"} left out; the last \${SHOWN_TOOL_IMAGES} follow.\`,
        }];
    const shown = images.slice(-SHOWN_TOOL_IMAGES).map(({ data, mimeType }) => ({ type: "image", data, mimeType }));
    return { ...result, output: [...result.output, ...note, ...shown] };
}
function errorResult(message) {`
}];

const root = dirname(fileURLToPath(import.meta.url));

// 'applied' (now), 'present' (before) or 'missing' (neither text is there).
export function apply(patch, base = root) {
  const path = join(base, patch.file);
  const text = readFileSync(path, 'utf8');
  if (text.includes(patch.after)) return 'present';
  if (text.split(patch.before).length !== 2) return 'missing';
  writeFileSync(path, text.replace(patch.before, patch.after));
  return 'applied';
}

const durable = 'node_modules/@earendil-works/pi-durable';
const rawReturn = '                return view;\n            }),\n            now: () => {';
const versionBound = [
  ['harness', 'd609227fdad775947555702fa75acccdee5300978f0ecc172b9e08eb26c548b5', [
    ['            registry: options.registry,', '            registry: options.registry,\n            omitUserEntry: options.omitUserEntry,'],
    ['export const Harness = {', 'export const Harness = {\n    userEntryProjection: 1,']
  ]],
  ['scheduler', 'bb028e6d009b71d75db9de729a96dd05e4e01b896c6d3e6719a30983d106428f', [
    ['#registry;\n    #models;', '#registry;\n    #omitUserEntry;\n    #models;'],
    ['this.#registry = options.registry;', 'this.#registry = options.registry;\n        this.#omitUserEntry = options.omitUserEntry;'],
    ['import { advanceRange,', 'import { projectUserEntries, advanceRange,'],
    [rawReturn, `                const kind = phase.task().definition.name;
                return this.#omitUserEntry !== undefined && invocation.conversationId === conversationId &&
                    (kind === "pi.generation" || kind === "pi.compaction") ? projectUserEntries(view, this.#omitUserEntry) : view;
            }),
            now: () => {`]
  ]],
  ['context', 'cf610240426976d92453f1c7aced3351a1a0b4469a4897acb1cdeb5f43890169', [
    ['function emptyView() {', `// Model-only projection: keep entry IDs and contribution slots for compaction checkpoints.
export function projectUserEntries(view, omitUserEntry) {
    const omitted = new Set();
    const contributions = view.contributions.map((messages, index) => {
        if (!messages.some((message) => message.role === "user") || !omitUserEntry(view.entries[index]))
            return messages;
        return messages.filter((message) => {
            if (message.role !== "user")
                return true;
            omitted.add(message);
            return false;
        });
    });
    // Users cannot affect tool/result pairing or the order of other messages.
    return omitted.size === 0 ? view : { ...view, contributions, messages: view.messages.filter((message) => !omitted.has(message)) };
}
function emptyView() {`]
  ]],
  // Pin the callers too: a new request, retry or summary path must not bypass this seam.
  ['generation', 'c47cbc7bedfb6e073dfee740acc7f3caceebdbc27ef714da0db3e13bb5c8134d', []],
  ['compaction', 'b5cc2294787fdf3513f42a6398cb1d3575ded6c0cf8dd9104e7819a9a7aafaba', []]
 ];

// Validate every source before writing any of them. An already installed patch
// must reverse to the same pinned source. Never write through shared links.
function pendingUserEntryProjection(base) {
  const local = realpathSync(base);
  const owned = file => {
    const path = join(local, durable, file);
    if (realpathSync(path) !== path || statSync(path).nlink !== 1) throw new Error('projection needs a private package copy');
    return path;
  };
  if (JSON.parse(readFileSync(owned('package.json'), 'utf8')).version !== '1.6.1') throw new Error('projection requires pi-durable 1.6.1');
  const writes = [];
  for (const [name, hash, replacements] of versionBound) {
    const path = owned(`dist/harness/${name}.js`);
    const text = readFileSync(path, 'utf8');
    const sha = value => createHash('sha256').update(value).digest('hex');
    let original = text;
    for (const [before, after] of [...replacements].reverse()) original = original.replace(after, before);
    if (sha(original) !== hash) throw new Error(`projection source changed: ${name}.js`);
    let patched = original;
    for (const [before, after] of replacements) {
      if (patched.split(before).length !== 2) throw new Error(`projection anchor changed: ${name}.js`);
      patched = patched.replace(before, after);
    }
    if (text !== original && text !== patched) throw new Error(`projection partly present: ${name}.js`);
    if (text !== patched) writes.push([path, patched]);
  }
  return writes;
}

export function installUserEntryProjection(base = root) {
  const writes = pendingUserEntryProjection(base);
  for (const [path, patched] of writes) writeFileSync(path, patched);
  return writes.length;
}

export function userEntryProjectionInstalled(base = root) {
  return pendingUserEntryProjection(base).length === 0;
}

// Codex can resend over a cached socket without rebuilding its payload.
// Put the voice check at the send; ordinary requests pass no callback.
const CODEX = 'node_modules/@earendil-works/pi-ai/dist/api/openai-codex-responses.js';
const codexSend = '        socket.send(JSON.stringify({ type: "response.create", ...requestBody }));';
const codexOptions = '        ...buildBaseOptions(model, context, options, apiKey),';
const checkedCodexOptions = codexOptions + '\n        beforeVoiceWebSocketRequest: options?.beforeVoiceWebSocketRequest,';
const checkedCodexSend = `        if (options?.beforeVoiceWebSocketRequest) {
            await options.beforeVoiceWebSocketRequest();
            options.signal?.throwIfAborted();
        }
${codexSend}`;

function codexVoiceGuard(base) {
  const path = join(realpathSync(base), CODEX);
  const text = readFileSync(path, 'utf8');
  const original = text.replace(checkedCodexOptions, codexOptions).replace(checkedCodexSend, codexSend);
  if (createHash('sha256').update(original).digest('hex') !== '2ad1b8b3f345b2c913fbc7ba16d1cc81e422f1a50e0db555793d14287895dbf4')
    throw new Error('Codex voice send has changed; review the actual send before enabling voice');
  return { path, text, patched: original.replace(codexOptions, checkedCodexOptions).replace(codexSend, checkedCodexSend) };
}

export function codexVoiceGuardInstalled(base = root) {
  try {
    const { text, patched } = codexVoiceGuard(base);
    return text === patched;
  } catch { return false; }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  try {
    if (installUserEntryProjection()) console.log('patches: pi-durable model-only user entry projection');
    const { path, text, patched } = codexVoiceGuard(root);
    if (text !== patched) {
      if (realpathSync(path) !== path || statSync(path).nlink !== 1) throw new Error('Codex voice send needs a private package copy');
      writeFileSync(path, patched);
      console.log('patches: pi-ai Codex voice send check');
    }
  } catch (error) {
    console.error(`patches: ${error.message}`);
    process.exit(1);
  }
  let failed = false;
  for (const patch of PATCHES) {
    const outcome = apply(patch);
    if (outcome === 'missing') { failed = true; console.error(`patches: ${patch.name}: its code has changed in ${patch.file}; review the fix against the new version`); }
    else if (outcome === 'applied') console.log(`patches: ${patch.name}`);
  }
  process.exit(failed ? 1 : 0);
}
