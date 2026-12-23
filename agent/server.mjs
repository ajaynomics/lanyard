import http from 'node:http';
import { timingSafeEqual } from 'node:crypto';
import { pathToFileURL } from 'node:url';
import { lstat, unlink, chmod } from 'node:fs/promises';
import { Readable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { isAbsolute, dirname, join } from 'node:path';
import { createRuntime, READINESS_REASONS } from './runtime.mjs';
import { lendingServer, validLending } from './subscription-lending.mjs';
import { DEFAULT_APPLICATION } from './subscription-credentials.mjs';
import { ApiError } from './state.mjs';
import { parseSize, boxdSettings } from './computers.mjs';
import { forgeFileCallbacks } from './forge-files.mjs';
import { PHONE_REPORT_BODY_BYTES, PHONE_SUMMARY_BODY_BYTES } from './phone-reports.mjs';
import { formatError } from './error-code.mjs';

function bearer(actual, token) {
  if (!token || typeof actual !== 'string') return false;
  const given = Buffer.from(actual), expected = Buffer.from(`Bearer ${token}`);
  return given.length === expected.length && timingSafeEqual(given, expected);
}
// A message may carry four 5 MB images, base64 (a third larger); every other
// body is small.
export const BODY_LIMIT = 1024 * 1024;
export const SUBMISSION_BODY_LIMIT = 32 * 1024 * 1024;
// A file's bytes stop arriving for this long: Rails or its source has stalled.
// There is no total time, so a big file is never cut for being big.
export const FILE_IDLE_MS = 60000;
// Rails answers most callbacks at once.
export const CALLBACK_MS = 10000;
// A saved sign-in's password is fetched from the password manager, which can
// take 15 to 25 seconds, before Rails spends the approval and hands it over
// once; given up on sooner it would reach nobody. A minute is over twice the
// slowest seen, inside the approval's own five minutes
// (Tool::SignInWithSavedPassword::FILL_WITHIN), and longer than Rails will
// spend the approval for (FETCH_WITHIN), so an answer too late to arrive here
// leaves the approval to use again. An approved card is fetched from Link the
// same way before it is handed over, so it waits as long.
export const SIGN_IN_WAIT_MS = 60000;
async function body(request, limit = BODY_LIMIT) {
  const chunks = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > limit) throw new ApiError(413, 'request_too_large');
    chunks.push(chunk);
  }
  let input;
  try { input = JSON.parse(Buffer.concat(chunks).toString('utf8')); } catch { throw new ApiError(400, 'invalid_json'); }
  // Every route reads named fields, so anything but an object is malformed.
  if (!input || typeof input !== 'object' || Array.isArray(input)) throw new ApiError(400, 'invalid_json');
  return input;
}
const send = (response, status, data) => {
  response.writeHead(status, { 'content-type': 'application/json', 'cache-control': 'no-store' });
  response.end(JSON.stringify(data));
};
export function railsCallbacks(config, fetchTransport = fetch) {
  const base = new URL(config.railsUrl);
  if (!['http:', 'https:'].includes(base.protocol) || base.username || base.password || !config.railsToken) throw new Error('rails_callback_configuration');
  async function call(path, data, signal, timeout = config.callbackMs ?? CALLBACK_MS) {
    let response;
    try {
      response = await fetchTransport(new URL(path, base), { method: 'POST', redirect: 'error',
        headers: { authorization: `Bearer ${config.railsToken}`, 'content-type': 'application/json' },
        body: JSON.stringify(data), signal: signal ? AbortSignal.any([signal, AbortSignal.timeout(timeout)]) : AbortSignal.timeout(timeout) });
    } catch (error) {
      // The caller's own abort is its own. Otherwise the message says why (never a URL), and the name stays.
      if (signal?.aborted) throw error;
      const why = error?.name === 'TimeoutError' ? `timed out after ${timeout} ms` : formatError(error?.cause ?? error);
      throw Object.assign(new Error(`rails_callback_failed: ${why}`, { cause: error }), { name: error?.name ?? 'Error' });
    }
    // The status lets a caller tell a refusal that will not change (404) from a hiccup.
    if (!response.ok) throw Object.assign(new Error(`rails_callback_failed: HTTP ${response.status}`), { status: response.status });
    // Frames and syncs answer 204 with no body.
    const text = await response.text();
    return text ? JSON.parse(text) : null;
  }
  // A file's bytes (agent/files.mjs), of any size: its length when Rails
  // says it, and its body as it arrives, never held whole. It fails when no
  // bytes come for fileIdleMs, however long the whole takes.
  async function fetchFile(data, signal, headers = {}) {
    const idleMs = config.fileIdleMs ?? FILE_IDLE_MS;
    const idle = new AbortController();
    let timer;
    const wait = () => { clearTimeout(timer); timer = setTimeout(() => idle.abort(new Error('file_stalled')), idleMs); timer.unref?.(); };
    wait();
    let response;
    try {
      response = await fetchTransport(new URL('/agent/files', base), { method: 'POST', redirect: 'error',
        headers: { authorization: `Bearer ${config.railsToken}`, 'content-type': 'application/json', ...headers },
        body: data === null ? undefined : JSON.stringify(data), signal: signal ? AbortSignal.any([signal, idle.signal]) : idle.signal });
    } catch (error) { clearTimeout(timer); throw error; }
    if (!response.ok || !response.body) { clearTimeout(timer); throw new Error('rails_callback_failed'); }
    clearTimeout(timer);
    const length = response.headers.get('content-length');
    // The clock runs only while waiting on Rails, not while the computer
    // takes a chunk. Returning early (a refusal) cancels the rest.
    const chunks = response.body[Symbol.asyncIterator]();
    const body = { [Symbol.asyncIterator]() { return this; },
      async next() { wait(); try { return await chunks.next(); } finally { clearTimeout(timer); } },
      async return() { clearTimeout(timer); await chunks.return?.().catch(() => {}); return { done: true, value: undefined }; } };
    return { size: length === null ? undefined : Number(length), body };
  }
  return { authorize: (scope, signal) => call('/agent/accesses', scope, signal),
    invoke: (invocation, signal) => call('/agent/invocations', invocation, signal,
      invocation.screenSignIn === true ? config.signInWaitMs ?? SIGN_IN_WAIT_MS : undefined),
    frame: data => call('/agent/frames', data), sync: data => call('/agent/syncs', data),
    signIn: (data, signal) => call('/agent/sign_ins', data, signal, config.signInWaitMs ?? SIGN_IN_WAIT_MS), fetchFile,
    fetchNotes: (data, signal) => call('/agent/files', { kind: 'notes', ...data }, signal),
    card: (data, signal) => call('/agent/cards', data, signal, config.signInWaitMs ?? SIGN_IN_WAIT_MS),
    helper: data => call('/agent/helpers', data),
    spriteImage: data => call('/agent/sprite_images', data),
    forgeFiles: forgeFileCallbacks(base, config.railsToken, fetchTransport, fetchFile),
    // A file for a call, up to the tool's limit in base64: given a minute.
    uploadFile: (data, signal) => call('/agent/uploads', data, signal, 60000),
    // Operator error signals to Rails (which forwards to GlitchTip); bounded by CALLBACK_MS.
    reportError: data => call('/agent/errors', data) };
}

// One sidecar-wide operator error reporter: always logs locally, and fires a
// single non-blocking POST to Rails when a category is given. Never awaited on
// a turn's path, no queue and no retry; any failure is swallowed and logged.
// A failed model turn's class and status go as their own fields, which Rails groups by.
export function createErrorReporter({ reportError, log = line => console.error(line) } = {}) {
  return (line, { category, class: errorClass, status } = {}) => {
    log(line);
    if (!reportError || !category) return;
    const fields = { ...(errorClass === undefined ? {} : { class: errorClass }), ...(status === undefined ? {} : { status }) };
    Promise.resolve()
      .then(() => reportError({ category, message: String(line).slice(0, 200), ...fields }))
      .catch(error => log(`sidecar: error report failed (${category}): ${formatError(error)}`));
  };
}

// The subscriptions signed in now. Rails offers a ChatGPT model only once its
// subscription is (ModelCatalog); a status that can't be read counts as not.
async function signedIn(subscriptions = {}, log = line => console.error(line)) {
  const connected = await Promise.all(Object.entries(subscriptions).map(async ([provider, custody]) =>
    (await custody.status().catch(error => {
      log(`sidecar: subscription ${provider} status check failed: ${formatError(error)}`);
      return null;
    }))?.connected === true ? provider : null));
  return connected.filter(Boolean);
}

export async function createServer(config, dependencies = {}) {
  let runtime, logError = dependencies.logError ?? dependencies.log ?? (line => console.error(line)), readiness = { ready: false, reason: 'configuration_required' };
  try {
    if (!config.sidecarToken || config.sidecarToken.length < 16 || config.sidecarToken === config.railsToken) throw new Error('transport_configuration');
    const callbacks = dependencies.authorize && dependencies.invoke ? {} : railsCallbacks(config, dependencies.fetch);
    logError = dependencies.logError ?? createErrorReporter({
      reportError: dependencies.reportError ?? callbacks.reportError,
      log: dependencies.log,
    });
    runtime = await createRuntime({ ...config, ...callbacks }, { ...dependencies, logError });
    // Lending needs a grant of its own to lend, and is never borrowed onward:
    // it lends that grant however the install's own calls are routed.
    if (config.claudeLend && (!validLending(config.claudeLend) || !runtime.lendable))
      throw new Error('claude_lending_invalid');
    readiness = { ready: true };
  } catch (error) {
    // Only a fixed category leaves the process: no path, token, stack or raw error.
    readiness = { ready: false, reason: READINESS_REASONS.includes(error?.message) ? error.message : 'configuration_or_storage_failure' };
  }
  const sockets = new Set();
  const server = http.createServer(async (request, response) => {
    try {
      const url = new URL(request.url, 'http://sidecar.local');
      if (request.method === 'GET' && url.pathname === '/up') return send(response, readiness.ready ? 200 : 503, readiness);
      if (!bearer(request.headers.authorization, config.sidecarToken)) throw new ApiError(401, 'unauthorized');
      if (!runtime || !readiness.ready) throw new ApiError(503, 'not_ready');
      if (request.method === 'POST' && url.pathname === '/v1/conversations') return send(response, 201, await runtime.create(await body(request)));
      // Deleted agents' conversations still waiting for a restart to be deleted (forget.mjs).
      if (request.method === 'GET' && url.pathname === '/v1/forgotten') return send(response, 200, await runtime.forgotten());
      if (request.method === 'GET' && url.pathname === '/v1/models') {
        const connected = [...new Set([
          ...(runtime.staticProviders ?? []),
          ...await signedIn({ ...runtime.subscriptions, ...runtime.apiKeys }, logError)
        ])];
        return send(response, 200, { ...runtime.catalogue(), signedIn: connected });
      }
      if (request.method === 'GET' && url.pathname === '/v1/computers/ssh/key') return send(response, 200, await runtime.sshKey(url.searchParams.get('keyring')));
      const sshEndpoint = url.pathname === '/v1/computers/ssh/endpoint';
      if (sshEndpoint || url.pathname === '/v1/computers/ssh/host') {
        if (request.method === 'GET') {
          const ports = url.searchParams.getAll('port');
          if (sshEndpoint ? ports.length !== 1 || !/^[0-9]{1,5}$/.test(ports[0]) : ports.length !== 0)
            throw new ApiError(422, 'invalid_computer');
          return send(response, 200, await runtime.sshHost({ host: url.searchParams.get('host'), user: url.searchParams.get('user'),
            keyring: url.searchParams.get('keyring'), port: sshEndpoint ? Number(ports[0]) : undefined }));
        }
        if (request.method === 'POST') {
          const { host, user, keyring, port, fingerprints } = await body(request);
          if (sshEndpoint ? port === undefined : port !== undefined) throw new ApiError(422, 'invalid_computer');
          return send(response, 200, await runtime.trustSshHost({ host, user, keyring, port }, fingerprints));
        }
      }
      // The owner console's calls (Rails decides who is the owner), one grant
      // per provider. Each change names the version it saw, so two tabs cannot
      // undo each other. The sign-in link is in start's answer only, never in status.
      const owner = url.pathname.match(/^\/v1\/subscriptions\/(anthropic|openai-codex|openai-chatgpt|google-ai-ultra)(?:\/(start|finish|disconnect))?$/);
      if (owner) {
        const [, provider, step] = owner;
        const subscription = runtime.subscriptions[provider];
        if (!subscription) throw new ApiError(404, 'subscription_not_configured');
        if (request.method === 'GET' && !step) return send(response, 200, await subscription.status());
        if (request.method !== 'POST' || !step) throw new ApiError(404, 'not_found');
        const input = await body(request);
        const answer = step === 'start' ? await subscription.start(input.version)
          : step === 'finish' ? await subscription.finish({ id: input.id, code: input.code }, input.version)
          : await subscription.disconnect(input.version);
        return send(response, answer.status, answer.data);
      }
      // The owner's pasted API key: set (checked with the provider first) or
      // removed, by version. Only its last four characters ever come back.
      const keyed = url.pathname.match(/^\/v1\/subscriptions\/(anthropic-api)(\/key)?$/);
      if (keyed) {
        const [, provider, key] = keyed;
        const custody = runtime.apiKeys[provider];
        if (!custody) throw new ApiError(404, 'subscription_not_configured');
        if (request.method === 'GET' && !key) return send(response, 200, await custody.status());
        if (!key || !['PUT', 'DELETE'].includes(request.method)) throw new ApiError(404, 'not_found');
        const input = await body(request);
        const answer = request.method === 'PUT' ? await custody.save(input.key, input.version) : await custody.remove(input.version);
        return send(response, answer.status, answer.data);
      }
      const phoneReport = url.pathname.match(/^\/v1\/conversations\/(\d+)\/(phone-summaries|phone-reports|sent-texts)$/);
      if (phoneReport && request.method === 'POST') {
        const [, id, action] = phoneReport;
        if (action === 'phone-summaries') return send(response, 200, await runtime.phoneSummary(id, await body(request, PHONE_SUMMARY_BODY_BYTES)));
        // A text the app already sent for the agent: kept in its thread, starting no run (phone-reports.mjs).
        return send(response, 200, await runtime[action === 'sent-texts' ? 'sentText' : 'phoneReport'](id, await body(request, PHONE_REPORT_BODY_BYTES)));
      }
      // One JSON-RPC message to a command connector on the conversation's computer.
      const connector = url.pathname.match(/^\/v1\/conversations\/(\d+)\/connectors\/([a-z][a-z0-9_]{0,19})\/rpc$/);
      if (connector && request.method === 'POST') return send(response, 200, await runtime.connector(connector[1], connector[2], await body(request)));
      // A message waiting for the agent: changed (PATCH), taken back (DELETE),
      // or moved one place (PUT its position).
      const position = url.pathname.match(/^\/v1\/conversations\/(\d+)\/queued\/(\d+)\/position$/);
      if (position && request.method === 'PUT') return send(response, 200, await runtime.moveQueued(position[1], { ...(await body(request)), id: position[2] }));
      const queued = url.pathname.match(/^\/v1\/conversations\/(\d+)\/queued\/(\d+)$/);
      if (queued && request.method === 'PATCH') return send(response, 200, await runtime.changeQueued(queued[1], { ...(await body(request)), id: queued[2] }));
      if (queued && request.method === 'DELETE') return send(response, 200, await runtime.withdrawQueued(queued[1],
        { actorId: url.searchParams.get('actorId'), workspaceId: url.searchParams.get('workspaceId'), id: queued[2] }));
      const phoneReply = url.pathname.match(/^\/v1\/conversations\/(\d+)\/phone-submissions\/(\d+)$/);
      if (phoneReply && request.method === 'GET') return send(response, 200, await runtime.phoneReply(phoneReply[1], {
        actorId: url.searchParams.get('actorId'), workspaceId: url.searchParams.get('workspaceId') }, phoneReply[2]));
      const computerRebase = url.pathname.match(/^\/v1\/conversations\/(\d+)\/computer\/rebase$/);
      if (computerRebase && request.method === 'POST') return send(response, 200, await runtime.rebaseComputer(computerRebase[1], await body(request)));
      // Its Sprite stopped, files kept (ComputerStopJob); 409 conversation_busy while its work still runs there.
      const computerStop = url.pathname.match(/^\/v1\/conversations\/(\d+)\/computer\/stop$/);
      if (computerStop && request.method === 'POST') return send(response, 200, await runtime.stopComputer(computerStop[1], await body(request)));
      // Its computer started before the first message (ComputerPrewarmJob): accepted at once, the start going on.
      const computerWake = url.pathname.match(/^\/v1\/conversations\/(\d+)\/computer\/wake$/);
      if (computerWake && request.method === 'POST') return send(response, 202, await runtime.wakeComputer(computerWake[1], await body(request)));
      const match = url.pathname.match(/^\/v1\/conversations\/(\d+)(?:\/(submissions|phone-chat-submissions|wakes|continuations|entries|cancellations|helper_cancellations|helper_messages|helpers|forks|compactions|export|computer|files))?$/);
      if (!match) throw new ApiError(404, 'not_found');
      const [, id, action] = match;
      const scope = { actorId: url.searchParams.get('actorId'), workspaceId: url.searchParams.get('workspaceId') };
      if (request.method === 'GET' && !action) {
        if (url.searchParams.has('digest')) {
          const identity = Object.fromEntries(['taskId', 'callId', 'digest'].map(key => [key, url.searchParams.get(key)]));
          return send(response, 200, await runtime.activeInvocation(id, scope, identity));
        }
        return send(response, 200, await runtime.snapshot(id, scope));
      }
      if (request.method === 'DELETE' && !action) return send(response, 202, await runtime.forget(id, scope));
      if (request.method === 'POST' && ['submissions', 'phone-chat-submissions'].includes(action))
        return send(response, 202, await runtime.submit(id, await body(request, SUBMISSION_BODY_LIMIT), action === 'phone-chat-submissions'));
      if (request.method === 'POST' && action === 'forks') return send(response, 201, await runtime.fork(id, await body(request)));
      if (request.method === 'POST' && action === 'files') return send(response, 200, await runtime.saveFiles(id, await body(request)));
      if (request.method === 'POST' && action === 'compactions') return send(response, 202, await runtime.compact(id, await body(request)));
      if (request.method === 'POST' && action === 'continuations') return send(response, 200, await runtime.continueAfterComputer(id, await body(request)));
      if (request.method === 'POST' && action === 'wakes') return send(response, 200, await runtime.wake(id, await body(request)));
      if (request.method === 'GET' && action === 'computer') return send(response, 200, await runtime.computer(id, scope, url.searchParams.get('computer'), url.searchParams.get('platform'), url.searchParams.get('service') ?? undefined));
      if (request.method === 'DELETE' && action === 'computer') return send(response, 200, await runtime.removeComputer(id, scope, url.searchParams.get('computer'), url.searchParams.get('platform'), url.searchParams.get('service') ?? undefined));
      if (request.method === 'GET' && action === 'entries') return send(response, 200,
        await runtime.entries(id, scope, url.searchParams.get('after'), url.searchParams.get('limit')));
      if (request.method === 'GET' && action === 'export') {
        const lines = await runtime.export(id, { ...scope, title: url.searchParams.get('title') });
        response.writeHead(200, { 'content-type': 'application/jsonl; charset=utf-8', 'cache-control': 'no-store' });
        // One line at a time: a line with pictures is megabytes. pipeline waits
        // on the reader, and a reader gone mid-export ends the lines' iterator
        // and rejects, so the catch below cuts the response; it never waits on
        // a 'drain' a closed socket won't give.
        return await pipeline(Readable.from((async function* () {
          for await (const line of lines) yield `${JSON.stringify(line)}\n`;
        })()), response);
      }
      if (request.method === 'POST' && action === 'cancellations') return send(response, 200, await runtime.cancel(id, await body(request)));
      // A background helper Rails starts for a step of a workflow, named by a call of its own.
      if (request.method === 'POST' && action === 'helpers') return send(response, 200, await runtime.startHelper(id, await body(request)));
      // One background helper, named by its call in the body (a call id may hold a slash).
      // Whether one background helper still runs, named by its call in the query.
      if (request.method === 'GET' && action === 'helpers') return send(response, 200, await runtime.helper(id, { ...scope, callId: url.searchParams.get('callId') }));
      if (request.method === 'POST' && action === 'helper_cancellations') return send(response, 200, await runtime.cancelHelper(id, await body(request)));
      if (request.method === 'POST' && action === 'helper_messages') return send(response, 200, await runtime.messageHelper(id, await body(request)));
      throw new ApiError(404, 'not_found');
    } catch (error) {
      // A body already begun cannot say it failed: cut it, so a reader sees it is incomplete.
      if (response.headersSent) response.destroy();
      else send(response, error.status ?? 500, error instanceof ApiError ? { error: error.category, ...(error.detail ? { message: error.detail } : {}) } : { error: 'operation_failed' });
    }
  });
  // The conversation's screen (GET /v1/conversations/:id/screen, a websocket
  // upgrade): Rails' bearer, the scope, the computer prefix, its size and
  // `keepImage=true` for a computer marked to keep its image, and
  // `idleStop=true` for a self-serve one that sleeps when idle, in the query;
  // `platform=boxd` for a boxd machine (Rails' Computer#platform), unsaid for a Sprite.
  // A retained screen (no prefix) says `keepImage` either way, since unsaid
  // there leaves its Sprite's guest files as they are (computers.mjs, wakeKept).
  // The request goes on to the screen's websockify as `GET /websockify`,
  // without the bearer, and then bytes are piped both ways; the sidecar never
  // reads the websocket's frames.
  server.on('upgrade', async (request, socket, head) => {
    socket.on('error', () => {});
    const refuse = (status, category) => socket.end(`HTTP/1.1 ${status} ${http.STATUS_CODES[status]}\r\n` +
      `content-type: application/json\r\ncache-control: no-store\r\nconnection: close\r\n\r\n${JSON.stringify({ error: category })}`);
    try {
      const url = new URL(request.url, 'http://sidecar.local');
      if (!bearer(request.headers.authorization, config.sidecarToken)) return refuse(401, 'unauthorized');
      if (!runtime || !readiness.ready) return refuse(503, 'not_ready');
      const match = url.pathname.match(/^\/v1\/conversations\/(\d+)\/screen$/);
      if (request.method !== 'GET' || !match) return refuse(404, 'not_found');
      const scope = { actorId: url.searchParams.get('actorId'), workspaceId: url.searchParams.get('workspaceId') };
      const prefix = url.searchParams.get('computer');
      const sshScreen = url.searchParams.get('sshScreen');
      const binding = url.searchParams.get('screenBinding');
      const size = url.searchParams.has('size') ? parseSize(url.searchParams.get('size')) : null;
      const keepImage = url.searchParams.get('keepImage');
      const keepImages = prefix !== null ? [null, 'true'] : sshScreen === null ? [null, 'true', 'false'] : [null];
      const idleStop = url.searchParams.get('idleStop');
      const platform = url.searchParams.get('platform');
      if (platform !== null && (platform !== 'boxd' || prefix === null)) return refuse(422, 'invalid_computer');
      if (size === undefined || !keepImages.includes(keepImage) || !(prefix !== null ? [null, 'true'] : [null]).includes(idleStop) || (sshScreen === null ? binding !== null :
          sshScreen !== 'true' || prefix !== null || size !== null || !/^[a-f0-9]{64}$/.test(binding ?? '')))
        return refuse(422, 'invalid_computer');
      const pipe = await runtime.screen(match[1], scope, prefix, size ?? undefined, sshScreen === 'true' ? { binding } : undefined,
        keepImage === null ? undefined : keepImage === 'true', idleStop === 'true', url.searchParams.get('service') ?? undefined, platform ?? undefined);
      if (socket.destroyed) return void pipe.kill();
      const headers = [];
      for (let i = 0; i < request.rawHeaders.length; i += 2) {
        const name = request.rawHeaders[i].toLowerCase();
        const allowed = sshScreen === 'true'
          ? /^(connection|upgrade|sec-websocket-(key|version|protocol|extensions))$/.test(name)
          : !['authorization', 'host'].includes(name);
        if (allowed) headers.push(`${request.rawHeaders[i]}: ${request.rawHeaders[i + 1]}`);
      }
      pipe.stdin.write(`GET /websockify HTTP/1.1\r\nHost: 127.0.0.1:6080\r\n${headers.join('\r\n')}\r\n\r\n`);
      if (head.length) pipe.stdin.write(head);
      pipe.stdin.on('error', () => {});
      pipe.stdout.pipe(socket);
      socket.pipe(pipe.stdin);
      socket.on('close', () => pipe.kill());
      pipe.on('close', () => socket.destroy());
    } catch (error) {
      refuse(error instanceof ApiError ? error.status : 500, error instanceof ApiError ? error.category : 'operation_failed');
    }
  });
  server.on('connection', socket => { sockets.add(socket); socket.on('close', () => sockets.delete(socket)); });
  runtime?.harness.closed.then(end => { if (end.kind === 'failed') readiness = { ready: false, reason: 'storage_failed' }; });
  const lending = config.claudeLend && readiness.ready ? lendingServer({ ...config.claudeLend,
    custody: runtime.lendable, lender: config.claudeLend.lender ?? DEFAULT_APPLICATION }) : null;
  return { server, runtime, readiness: () => readiness,
    // Loopback TCP by default. With `socketPath` (absolute), a Unix socket with
    // mode 0600 instead, for a co-located Rails container sharing the volume.
    // A leftover socket file is replaced only when it is a socket: this process
    // already holds the store, so its previous owner has exited.
    async listen(port = config.port ?? 4397) {
      if (config.socketPath !== undefined) {
        if (typeof config.socketPath !== 'string' || !isAbsolute(config.socketPath)) throw new Error('invalid_socket_path');
        const existing = await lstat(config.socketPath).catch(error => { if (error.code === 'ENOENT') return null; throw error; });
        if (existing && !existing.isSocket()) throw new Error('socket_path_occupied');
        if (existing && readiness.ready) await unlink(config.socketPath);
        await new Promise((resolve, reject) => { server.once('error', reject); server.listen(config.socketPath, resolve); });
        await chmod(config.socketPath, 0o600);
        await lending?.listen();
        return { socketPath: config.socketPath };
      }
      await lending?.listen();
      await new Promise((resolve, reject) => { server.once('error', reject); server.listen(port, '127.0.0.1', resolve); });
      return server.address();
    },
    async close() { const closed = new Promise(resolve => server.close(resolve)); for (const socket of sockets) socket.destroy();
      await closed; await lending?.close(); await runtime?.close(); }
  };
}

// Claude, and OpenAI's Codex models, through a subscription signed in from
// Rails' owner console: each grant file sealed with the one vault key for the
// install's name and a scope, SUBSCRIPTION_VAULT_SCOPE, else
// DEPLOYMENT_ENVIRONMENT, so renaming the environment need not lock the agents
// out of their models. The scope is read only where a file is set, and with
// neither it stops rather than open the grants under a scope nobody chose.
export function subscriptionSettings({ claude, chatgpt, vaultKey, scope, environment, application }) {
  const sealed = file => {
    if (!file) return undefined;
    const named = [scope, environment].find(value => value?.trim());
    if (!named) throw new Error('A subscription file is set, but neither SUBSCRIPTION_VAULT_SCOPE nor DEPLOYMENT_ENVIRONMENT is: set the scope its grants were sealed for.');
    return { file, vaultKey, environment: named, application: application || undefined };
  };
  return { claudeSubscription: sealed(claude), chatgptSubscription: sealed(chatgpt) };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const app = await createServer({ storePath: process.env.AGENT_STORE,
    openaiApiKey: process.env.OPENAI_API_KEY, anthropicApiKey: process.env.ANTHROPIC_API_KEY,
    // The AI gateway (ai-gateway.mjs): both or neither, and the key's header.
    gatewayUrl: process.env.GATEWAY_URL, gatewayKey: process.env.GATEWAY_KEY, gatewayHeader: process.env.GATEWAY_HEADER,
    ...subscriptionSettings({ claude: process.env.CLAUDE_SUBSCRIPTION_FILE, chatgpt: process.env.CHATGPT_SUBSCRIPTION_FILE,
      vaultKey: process.env.SUBSCRIPTION_VAULT_KEY, scope: process.env.SUBSCRIPTION_VAULT_SCOPE,
      environment: process.env.DEPLOYMENT_ENVIRONMENT, application: process.env.AGENT_APPLICATION }),
    googleAiUltraClientId: process.env.GOOGLE_AI_ULTRA_CLIENT_ID, googleAiUltraClientSecret: process.env.GOOGLE_AI_ULTRA_CLIENT_SECRET,
    // Two installs on one Claude subscription (subscription-lending.mjs): the
    // owner lends on one socket, the other borrows from it, both with the secret.
    claudeLend: process.env.CLAUDE_SUBSCRIPTION_LEND_SOCKET ? { socketPath: process.env.CLAUDE_SUBSCRIPTION_LEND_SOCKET,
      secret: process.env.CLAUDE_SUBSCRIPTION_LENDING_SECRET, lender: process.env.AGENT_APPLICATION || undefined } : undefined,
    claudeBorrow: process.env.CLAUDE_SUBSCRIPTION_BORROW_SOCKET ? { socketPath: process.env.CLAUDE_SUBSCRIPTION_BORROW_SOCKET,
      secret: process.env.CLAUDE_SUBSCRIPTION_LENDING_SECRET } : undefined,
    // Or from several lenders, named and in order, falling back from one to
    // the next at a usage limit (claude-routes.mjs): Rails' PI_DURABLE__CLAUDE_ROUTES.
    claudeRoutes: process.env.CLAUDE_ROUTES ? { routes: process.env.CLAUDE_ROUTES,
      secret: process.env.CLAUDE_SUBSCRIPTION_LENDING_SECRET } : undefined,
    // Or OpenAI through a lender's "Sign in with ChatGPT" (chatgpt-lending.mjs),
    // borrowed like Claude above, with the same secret.
    chatgptBorrow: process.env.CHATGPT_SUBSCRIPTION_BORROW_SOCKET ? { socketPath: process.env.CHATGPT_SUBSCRIPTION_BORROW_SOCKET,
      secret: process.env.CLAUDE_SUBSCRIPTION_LENDING_SECRET } : undefined,
    // `local` offers the free scripted stand-in model (agent/local-model.mjs).
    modelMode: process.env.AGENT_MODEL_MODE, sidecarToken: process.env.SIDECAR_TOKEN,
    railsToken: process.env.RAILS_TOKEN, railsUrl: process.env.RAILS_URL,
    // Unset means `none`: no file/shell tools. See EXECUTION_MODES in runtime.mjs.
    execution: process.env.AGENT_EXECUTION_MODE,
    // An agent may use a Sprite as its computer only with a token and an image
    // (agent/computers.mjs). The bridge reads SPRITES_* from this environment.
    sprites: process.env.SPRITES_TOKEN ? { token: process.env.SPRITES_TOKEN, image: process.env.SPRITES_IMAGE } : undefined,
    // And a boxd machine with the boxd key (boxdSettings); boxd-bridge.mjs reads BOXD_API_KEY itself.
    boxd: boxdSettings(process.env),
    // An agent may use a folder on a machine over SSH (agent/ssh-computers.mjs);
    // its key pair and trusted hosts live here, beside the store.
    ssh: process.env.AGENT_STORE ? { dir: join(dirname(process.env.AGENT_STORE), 'ssh') } : undefined,
    // `isolated` runs tool shells without a network; see SHELL_NETWORK_MODES.
    shellNetwork: process.env.AGENT_SHELL_NETWORK,
    port: Number(process.env.PORT ?? 4397),
    // Absolute Unix socket path instead of loopback TCP; see listen().
    socketPath: process.env.AGENT_SOCKET });
  await app.listen();
  process.stdout.write(JSON.stringify({ category: app.readiness().ready ? 'ready' : 'not_ready' }) + '\n');
  let stopping = false;
  const stop = async () => { if (stopping) return; stopping = true; await app.close(); };
  process.once('SIGTERM', stop); process.once('SIGINT', stop);
}
