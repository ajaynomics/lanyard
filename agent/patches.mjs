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

// Until earendil-works/pi#12644 ships (https://github.com/earendil-works/pi/issues/12644),
// then drop it: Durable asks for a summary in a request of its own, with another
// system prompt, no tools, the thread flattened to text and no cache, so none of
// it reads the cache the conversation wrote. An Anthropic model is asked instead
// in the conversation's own request, as it was before the first message the
// summary keeps, through the generation's beforeRequest and beforeProviderRequest hooks, in its session
// and cached as the conversation is, with one user message after it asking for
// the summary; tool choice and thinking are the conversation's. Other providers
// keep Durable's request. So does a thread with no room left for the prompt and
// the summary (after an overflow), decided by size before any request: Durable's
// request reads only the part before the cut. A reply with a tool call fails the
// summary, which is never asked again the other way. test/cached-compaction.test.mjs.
const cachedSummary = [
  ['import { orderToolResults } from "./context.js";', 'import { agentHooks } from "./agent.js";\nimport { orderToolResults } from "./context.js";'],
  ['            const now = runtime.now();\n            const messages = [\n', `            const now = runtime.now();
            // Core's agent/patches.mjs, until earendil-works/pi#12644: an Anthropic model reads the conversation's cache.
            // Decided by size before any request: a thread with no room left for the prompt and the summary takes Durable's.
            const prompt = cachedSummaryPrompt(task.input.instructions, now);
            const cached = model.api === "anthropic-messages" &&
                (model.contextWindow <= 0 || estimateContext(view, [prompt]) + maxTokens <= model.contextWindow);
            const messages = cached ? await cachedSummaryMessages(runtime, view, cut, prompt, context) : [
`],
  ['            const { deferred: _deferred, ...forwarded } = streamOptions;\n            const options = {\n                ...forwarded,\n                cacheRetention: "none",\n', `            const { deferred: _deferred, ...forwarded } = streamOptions;
            const options = {
                ...forwarded,
                ...(cached ? { onPayload: (payload) => providerPayload(runtime, model, payload, context) } : { cacheRetention: "none" }),
`],
  ['                const live = await tx.doc(LiveDoc, runtime.conversationId);\n                if (summary !== undefined)\n', `                const live = await tx.doc(LiveDoc, runtime.conversationId);
                if (cached && message.content.some((content) => content.type === "toolCall"))
                    return cachedSummaryFailed(live, runtime, new CachedSummaryError("tool_call", "Summarization failed: the model called a tool instead of writing the summary"));
                if (summary !== undefined)
`],
  ['/** Place a summary supplied by a hook in its own commit. */', `/** A summary asked in the conversation's own request that failed (Core's agent/patches.mjs, earendil-works/pi#12644). */
class CachedSummaryError extends Error {
    constructor(reason, message) {
        super(message);
        this.name = "CachedSummaryError";
        this.reason = reason;
    }
}
const CACHED_SUMMARY_PROMPT = "Do not continue the conversation above, answer anything in it or call a tool.\\n\\n" + SUMMARIZATION_PROMPT;
/**
 * Each of the generation's own hooks named \`name\`, as its request runs them, so this request starts as the conversation's
 * did. A hook that throws fails the summary rather than sending a request that differs from the conversation's.
 */
async function generationHooks(runtime, name, invoke, context) {
    for (const { handlers } of agentHooks(await runtime.agent(context), "pi.generation")) {
        if (typeof handlers[name] === "function")
            await invoke(handlers[name].bind(handlers));
    }
}
/** The summary prompt that follows the conversation's own request. */
function cachedSummaryPrompt(instructions, now) {
    const focus = instructions === undefined ? "" : "\\n\\nAdditional focus: " + instructions;
    return { role: "user", content: [{ type: "text", text: CACHED_SUMMARY_PROMPT + focus }], timestamp: now };
}
/**
 * The conversation's request as it was before the first message the summary keeps, as its \`beforeRequest\` hooks leave
 * it, then the summary prompt. What is kept stays in full after the summary, so a summary of it too would tell it twice.
 */
async function cachedSummaryMessages(runtime, view, cut, prompt, context) {
    const [lead] = view.messages;
    const replacing = summarizedMessages(view, cut);
    let messages = lead?.role === "system" ? [lead, ...replacing.filter((message) => message !== lead)] : replacing;
    await generationHooks(runtime, "beforeRequest", async (hook) => {
        const replaced = await hook({ messages }, runtime, context);
        if (replaced !== undefined)
            messages = replaced.messages;
    }, context);
    return [...messages, prompt];
}
/** The generation's \`beforeProviderRequest\` chain over the provider body. */
async function providerPayload(runtime, model, payload, context) {
    let current = payload;
    await generationHooks(runtime, "beforeProviderRequest", async (hook) => {
        const replaced = await hook({ model, payload: current }, runtime, context);
        if (replaced !== undefined)
            current = replaced.payload;
    }, context);
    return current;
}
/** Fail the compaction with \`error\`; nothing asks for the summary again. */
function cachedSummaryFailed(live, runtime, error) {
    failCompactionStatus(live, runtime.taskId, error.message);
    return { status: "terminal", outcome: { status: "failed", error: { message: error.message, detail: { reason: error.reason } } } };
}
/** Place a summary supplied by a hook in its own commit. */`]
];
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
  ['generation', '3272bc1e20db12df9f68af2e268b1e08d10a80cf790c1347ba30e323d51454cc', []],
  ['compaction', '5be53169f4a71ba9fce9aa9db171a48303839f875aca445b93780b14c7ff4375', cachedSummary]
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
  if (JSON.parse(readFileSync(owned('package.json'), 'utf8')).version !== '1.10.0') throw new Error('projection requires pi-durable 1.10.0');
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
  if (createHash('sha256').update(original).digest('hex') !== '8bcfc825f0304c77b2d13c6bbe4502987c75c3e88c53fc87fea07d8f2c6e71ce')
    throw new Error('Codex voice send has changed; review the actual send before enabling voice');
  return { path, text, patched: original.replace(codexOptions, checkedCodexOptions).replace(codexSend, checkedCodexSend) };
}

export function codexVoiceGuardInstalled(base = root, logError = line => console.error(line)) {
  try {
    const { text, patched } = codexVoiceGuard(base);
    return text === patched;
  } catch (error) {
    logError(`patches: codex voice guard check failed: ${error?.message ?? error}`);
    return false;
  }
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
