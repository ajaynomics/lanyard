import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { Agent } from 'undici';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { UsageDoc } from '@earendil-works/pi-durable';
import { createRuntime, ownToolNames, SIDECAR_TOOL_NAMES } from '../runtime.mjs';
import { GOOGLE_AI_ULTRA_PROVIDER } from '../google-ai-ultra-subscription.mjs';
import { webFetchExtension, WEB_FETCH_EXTENSION, FETCH_MODEL, isPublicIp } from '../web-fetch.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';
import { privateDir } from './processes.mjs';
import { nonLocalAttempts } from './local-only.mjs';
import { waitFor } from './wait-for.mjs';

const scope = { actorId: 'alice', workspaceId: 'one' };
const PUBLIC_DNS = async () => [{ address: '93.184.216.34', family: 4 }];
const toolUse = (name, args, id = 'toolu_1') => message(call(name, args, { id }), { stopReason: 'toolUse' });
const textOf = result => result.output.map(part => part.text).join('\n');

const sse = events => new Response(
  events.map(event => `event: ${event.event_type}\ndata: ${JSON.stringify(event)}\n\n`).join('') + 'data: [DONE]\n\n',
  { status: 200, headers: { 'content-type': 'text/event-stream' } }
);

const geminiUrlContextSuccess = ({ url, answer = 'Example Docs explains the release.', title = 'Example Docs' }) => sse([
  { event_type: 'step.start', index: 0, step: { type: 'url_context_call', id: 'uc_1', arguments: { urls: [url] } } },
  { event_type: 'step.stop', index: 0 },
  { event_type: 'step.start', index: 1, step: { type: 'url_context_result', call_id: 'uc_1', result: [{ url, status: 'success' }] } },
  { event_type: 'step.stop', index: 1 },
  { event_type: 'step.start', index: 2, step: { type: 'model_output' } },
  { event_type: 'step.delta', index: 2, delta: { type: 'text', text: answer } },
  { event_type: 'step.delta', index: 2, delta: { type: 'text_annotation_delta', annotations: [{ type: 'url_citation', url, title }] } },
  { event_type: 'step.stop', index: 2 },
  { event_type: 'interaction.completed', interaction: { id: 'int_1', status: 'completed', usage: {
    total_input_tokens: 900, total_cached_tokens: 100, total_output_tokens: 55, total_thought_tokens: 15, total_tokens: 970 } } }
]);

const geminiUrlContextError = ({ url, status = 'error', viaDelta = false }) => sse([
  { event_type: 'step.start', index: 0, step: { type: 'url_context_call', id: 'uc_1', arguments: { urls: [url] } } },
  { event_type: 'step.stop', index: 0 },
  ...(viaDelta
    ? [{ event_type: 'step.start', index: 1, step: { type: 'url_context_result', call_id: 'uc_1', result: [] } },
      { event_type: 'step.delta', index: 1, delta: { type: 'url_context_result', result: [{ url, status }] } }]
    : [{ event_type: 'step.start', index: 1, step: { type: 'url_context_result', call_id: 'uc_1', result: [{ url, status }] } }]),
  { event_type: 'step.stop', index: 1 },
  { event_type: 'step.start', index: 2, step: { type: 'model_output' } },
  { event_type: 'step.delta', index: 2, delta: { type: 'text', text: 'I could not read that URL.' } },
  { event_type: 'step.stop', index: 2 },
  { event_type: 'interaction.completed', interaction: { id: 'int_2', status: 'completed', usage: {
    total_input_tokens: 200, total_cached_tokens: 0, total_output_tokens: 10, total_thought_tokens: 0, total_tokens: 210 } } }
]);

// Simulates real Fetch redirect handling so a mutant dropping `redirect: 'manual'`
// actually follows redirects into the blocked target instead of getting a raw 302.
function redirectAwareFetch(handler) {
  return async function mockFetch(url, init = {}) {
    let current = typeof url === 'string' ? url : url.href;
    for (let hops = 0; hops < 10; hops++) {
      const response = await handler(current, init);
      if (init.redirect === 'manual' || ![301, 302, 303, 307, 308].includes(response.status)) return response;
      const location = response.headers.get('location');
      if (!location) return response;
      current = new URL(location, current).href;
    }
    throw new Error('too many simulated redirects');
  };
}

function makeTool({ provider = 'anthropic', modelId = 'claude-sonnet-5-5', credential, reserve, timeoutMs = 5000, fetch, lookup = PUBLIC_DNS, maxBytes, timeoutSignal } = {}) {
  const extension = webFetchExtension({ credential, reserve, timeoutMs, fetch, lookup, maxBytes, timeoutSignal });
  assert.equal(extension.name, WEB_FETCH_EXTENSION);
  const tool = extension.tools.find(each => each.name === 'web_fetch');
  assert.ok(tool, 'web_fetch tool defined');
  const api = { conversationId: 1, agent: async () => ({ model: { provider, modelId } }) };
  return (args, signal) => tool.execute(args, api, { ...ctx, abortSignal: signal });
}

async function wait(runtime, submission) {
  const result = await (await runtime.harness.submission(submission.id, ctx)).wait(ctx);
  assert.equal(result.status, 'done', JSON.stringify(result));
}

async function runtimeFixture(t, provider, deps = {}) {
  const cwd = await privateDir('omakase-web-fetch-');
  const rails = railsStandIn();
  const runtime = await createRuntime({ storePath: join(cwd, 'state.sqlite') }, {
    ...provider,
    authorize: async requested => ({ ...requested, allowed: true, cwd }),
    invoke: rails.invoke,
    ...deps
  });
  t.after(() => runtime.close());
  const { id } = await runtime.create({ ...scope, requestId: 'create' });
  return { runtime, id, cwd };
}

// ---- Mode A: Gemini url_context -----------------------------------------------------------------

test('Gemini google-ai-ultra uses native url_context with citations and usage', async () => {
  const requests = [];
  const dnsCalls = [];
  const targetUrl = 'https://docs.example.test/guide';
  const run = makeTool({
    provider: GOOGLE_AI_ULTRA_PROVIDER,
    modelId: 'gemini-4-neon',
    credential: async id => id === GOOGLE_AI_ULTRA_PROVIDER ? { type: 'api_key', key: 'example-grant' } : undefined,
    reserve: async () => ({ allowed: true }),
    lookup: async host => { dnsCalls.push(host); return PUBLIC_DNS(); },
    fetch: async (url, init) => {
      requests.push({ url, init });
      return geminiUrlContextSuccess({ url: targetUrl, answer: 'Release 2.0 adds streaming.', title: 'Guide 2.0' });
    }
  });
  const before = nonLocalAttempts();
  const result = await run({ url: targetUrl, query: 'What is new in 2.0?' });

  assert.equal(result.isError, undefined);
  assert.equal(requests.length, 1);
  assert.equal(dnsCalls.length, 0, 'native url_context does not hit host HTTP');
  const [{ url, init }] = requests;
  assert.equal(url, 'https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota');
  assert.equal(init.method, 'POST');
  assert.equal(init.headers.authorization, 'Bearer example-grant');
  assert.equal(init.headers.dpop, undefined);
  assert.match(init.headers['user-agent'] ?? '', /^pi\//);
  const body = JSON.parse(init.body);
  assert.equal(body.model, FETCH_MODEL);
  assert.equal(body.store, false);
  assert.equal(body.stream, true);
  assert.deepEqual(body.tools, [{ type: 'url_context' }]);
  assert.equal(body.generation_config.thinking_level, 'low');
  assert.equal(body.generation_config.max_output_tokens, 4096);
  assert.match(body.input[0].content[0].text, /https:\/\/docs\.example\.test\/guide/);
  assert.match(body.input[0].content[0].text, /What is new in 2\.0\?/);

  const text = textOf(result);
  assert.match(text, /Release 2\.0 adds streaming\./);
  assert.match(text, /Sources:\n- \[Guide 2\.0\]\(https:\/\/docs\.example\.test\/guide\)/);
  assert.equal(result.usage.input, 800);
  assert.equal(result.usage.cacheRead, 100);
  assert.equal(result.usage.output, 70);
  assert.equal(result.usage.totalTokens, 970);
  assert.equal(nonLocalAttempts(), before);
});

test('Gemini url_context status error falls back cleanly to lightweight HTTP fetch', async () => {
  for (const viaDelta of [false, true]) {
    const seen = [];
    const targetUrl = 'https://docs.example.test/article';
    const run = makeTool({
      provider: GOOGLE_AI_ULTRA_PROVIDER,
      modelId: 'gemini-4-neon',
      credential: async id => id === GOOGLE_AI_ULTRA_PROVIDER ? { type: 'api_key', key: 'example-grant' } : undefined,
      reserve: async () => ({ allowed: true }),
      lookup: PUBLIC_DNS,
      fetch: async (url, init) => {
        seen.push({ url, method: init?.method ?? 'GET' });
        if (url.includes('interactions:createPerUserQuota')) return geminiUrlContextError({ url: targetUrl, status: 'error', viaDelta });
        return new Response('<html><head><title>Fallback Page</title></head><body><h1>Hello</h1><p>Direct HTTP body.</p></body></html>',
          { status: 200, headers: { 'content-type': 'text/html; charset=utf-8' } });
      }
    });
    const result = await run({ url: targetUrl });
    assert.equal(result.isError, undefined, `viaDelta=${viaDelta}`);
    assert.equal(seen.length, 2, `tried Gemini then fell back to HTTP (viaDelta=${viaDelta})`);
    assert.equal(seen[1].url, targetUrl);
    const text = textOf(result);
    assert.match(text, /Title: Fallback Page/);
    assert.match(text, /Direct HTTP body\./);
    assert.doesNotMatch(text, /I could not read that URL/);
  }
});

test('Gemini falls back cleanly to HTTP fetch when signed out or provider fails', async () => {
  const targetUrl = 'https://plain.example.test/readme.md';
  for (const [label, credential, geminiResponse] of [
    ['signed out', async () => undefined, null],
    ['provider 503', async () => ({ type: 'api_key', key: 'example-grant' }), () => new Response('down', { status: 503 })],
    ['reserve refused', async () => ({ type: 'api_key', key: 'example-grant' }), null]
  ]) {
    const seen = [];
    const run = makeTool({
      provider: GOOGLE_AI_ULTRA_PROVIDER,
      modelId: 'gemini-4-neon',
      credential,
      reserve: label === 'reserve refused' ? async () => { throw new Error('gateway_only'); } : async () => ({ allowed: true }),
      lookup: PUBLIC_DNS,
      fetch: async url => {
        seen.push(url);
        if (url.includes('interactions:createPerUserQuota') && geminiResponse) return geminiResponse();
        return new Response('# Notes\nAll good.', { status: 200, headers: { 'content-type': 'text/markdown' } });
      }
    });
    const result = await run({ url: targetUrl });
    assert.equal(result.isError, undefined, label);
    assert.match(textOf(result), /# Notes\nAll good\./, label);
    assert.ok(seen.includes(targetUrl), label);
  }
});

test('an agent\'s own credential never reads with the install\'s grant: no Interactions call, the page is read directly', async () => {
  const seen = [];
  const targetUrl = 'https://docs.example.test/own';
  const run = makeTool({
    provider: GOOGLE_AI_ULTRA_PROVIDER,
    modelId: 'gemini-4-neon',
    credential: async id => id === GOOGLE_AI_ULTRA_PROVIDER ? { type: 'api_key', key: 'example-grant' } : undefined,
    reserve: async () => ({ allowed: true, modelCredential: { kind: 'google-ai-ultra', id: 7 } }),
    lookup: PUBLIC_DNS,
    fetch: async (url, init) => {
      seen.push({ url, method: init?.method ?? 'GET' });
      return new Response('Read directly.', { status: 200, headers: { 'content-type': 'text/plain' } });
    }
  });
  const result = await run({ url: targetUrl });
  assert.equal(result.isError, undefined);
  assert.deepEqual(seen, [{ url: targetUrl, method: 'GET' }], 'no POST to Interactions, only the direct read');
  assert.match(textOf(result), /Read directly\./);
});

// ---- Mode B: Lightweight HTTP fetch (HTML, text/JSON, binary refusal) ---------------------------

test('non-Gemini models use lightweight HTTP fetch directly: HTML via pageText, plain text, JSON and binary refusal', async () => {
  let reserved = 0;
  const runWith = (responseFactory, provider = 'anthropic') => makeTool({
    provider,
    credential: async () => ({ type: 'api_key', key: 'should-never-be-used' }),
    reserve: async () => { reserved++; return { allowed: true }; },
    lookup: PUBLIC_DNS,
    fetch: async (url, init) => {
      assert.equal(init.redirect, 'manual');
      assert.equal(init.headers?.authorization, undefined);
      return responseFactory(url);
    }
  });

  // HTML via pageText (strips script/style, decodes entities, extracts title)
  const htmlRes = await runWith(() => new Response(
    '<!doctype html><html><head><title>Status &amp; News</title><style>.x{color:red}</style></head>' +
    '<body><script>evil()</script><h1>System OK</h1><p>All green.</p></body></html>',
    { status: 200, headers: { 'content-type': 'text/html; charset=utf-8' } }
  ))({ url: 'https://status.example.test/' });
  assert.equal(htmlRes.isError, undefined);
  assert.match(textOf(htmlRes), /Fetched https:\/\/status\.example\.test\//);
  assert.match(textOf(htmlRes), /Title: Status & News/);
  assert.match(textOf(htmlRes), /System OK\nAll green\./);
  assert.doesNotMatch(textOf(htmlRes), /evil\(\)|color:red/);

  // Plain text and JSON truncated at 6000 chars with ellipsis
  const longText = 'A'.repeat(7000);
  const plainRes = await runWith(() => new Response(longText, { status: 200, headers: { 'content-type': 'text/plain' } }))({ url: 'https://files.example.test/log.txt' });
  assert.equal(plainRes.isError, undefined);
  assert.ok(textOf(plainRes).includes(`${'A'.repeat(6000)}…`));
  assert.ok(!textOf(plainRes).includes('A'.repeat(6001)));

  const jsonRes = await runWith(() => new Response(JSON.stringify({ ok: true, count: 3 }), { status: 200, headers: { 'content-type': 'application/json' } }))({ url: 'https://api.example.test/info.json' });
  assert.equal(jsonRes.isError, undefined);
  assert.match(textOf(jsonRes), /"count":3/);

  // Binary content types refused cleanly without reading the stream
  for (const contentType of ['image/png', 'application/pdf', 'application/octet-stream']) {
    let cancelled = false;
    const body = new ReadableStream({
      pull(controller) { controller.enqueue(new Uint8Array([0x89, 0x50, 0x4e, 0x47])); },
      cancel() { cancelled = true; }
    });
    const binRes = await runWith(() => new Response(body, { status: 200, headers: { 'content-type': contentType } }))({ url: 'https://cdn.example.test/asset' });
    assert.equal(binRes.isError, true, contentType);
    assert.match(textOf(binRes), new RegExp(contentType.replace('/', '\\/')));
    assert.equal(cancelled, true, `binary stream cancelled (${contentType})`);
  }

  assert.equal(reserved, 0, 'non-Gemini HTTP fetch does not reserve a model request');
});

// ---- SSRF protection: DNS blocklist & manual redirects ------------------------------------------

test('SSRF: refuses non-public URLs before calling Gemini, DNS or HTTP', async () => {
  let calls = 0;
  const run = makeTool({
    provider: GOOGLE_AI_ULTRA_PROVIDER,
    modelId: 'gemini-4-neon',
    credential: async () => { calls++; return { type: 'api_key', key: 'example-grant' }; },
    reserve: async () => { calls++; return { allowed: true }; },
    lookup: async () => { calls++; return PUBLIC_DNS(); },
    fetch: async () => { calls++; return new Response('nope'); }
  });
  for (const bad of ['http://127.0.0.1/secret', 'http://localhost:3000/', 'http://169.254.169.254/latest', 'file:///etc/passwd', 'https://user:pass@example.test/', 'http://[::1]/']) {
    const result = await run({ url: bad });
    assert.equal(result.isError, true, bad);
  }
  assert.equal(calls, 0, 'nothing called for rejected URLs');
});

test('SSRF: refuses private, loopback, link-local, CGNAT, unspecified, multicast and IPv4-mapped IPv6 DNS results', async () => {
  const blockedIps = [
    ['127.0.0.1', 4], ['10.0.0.1', 4], ['172.16.0.1', 4], ['192.168.1.1', 4],
    ['169.254.169.254', 4], ['100.64.0.1', 4], ['0.0.0.0', 4], ['224.0.0.1', 4], ['240.0.0.1', 4],
    ['::1', 6], ['::', 6], ['fc00::1', 6], ['fd12::1', 6], ['fe80::1', 6], ['fe80::1%eth0', 6], ['ff02::1', 6],
    ['::ffff:127.0.0.1', 6], ['::ffff:169.254.169.254', 6], ['::ffff:10.0.0.1', 6], ['::ffff:7f00:1', 6]
  ];
  for (const [address, family] of blockedIps) {
    assert.equal(isPublicIp(address), false, `isPublicIp should reject ${address}`);
    let fetched = 0;
    const run = makeTool({
      lookup: async () => [{ address: '93.184.216.34', family: 4 }, { address, family }],
      fetch: async () => { fetched++; return new Response('secret', { status: 200, headers: { 'content-type': 'text/plain' } }); }
    });
    const result = await run({ url: 'https://rebind.example.test/data' });
    assert.equal(result.isError, true, `should refuse DNS answer ${address}`);
    assert.equal(fetched, 0, `fetch must not run when DNS includes ${address}`);
  }
});

test('SSRF: refuses 302 redirects to 127.0.0.1, 169.254.169.254, and private-DNS hosts, while following safe public redirects', async () => {
  for (const target of ['http://127.0.0.1/secret', 'http://169.254.169.254/latest/meta-data/', 'https://internal.example.test/secret']) {
    const requested = [];
    const run = makeTool({
      lookup: async host => host === 'internal.example.test'
        ? [{ address: '169.254.169.254', family: 4 }]
        : [{ address: '93.184.216.34', family: 4 }],
      fetch: redirectAwareFetch(async url => {
        requested.push(url);
        if (url === 'https://start.example.test/go') return new Response(null, { status: 302, headers: { location: target } });
        return new Response('SECRET-INTERNAL-DATA', { status: 200, headers: { 'content-type': 'text/plain' } });
      })
    });
    const result = await run({ url: 'https://start.example.test/go' });
    assert.equal(result.isError, true, `redirect to ${target} must be refused`);
    assert.deepEqual(requested, ['https://start.example.test/go'], `must never request ${target}`);
    assert.doesNotMatch(textOf(result), /SECRET-INTERNAL-DATA/);
  }

  // A redirect the DNS check would not catch: publicUrl refuses it on the hop itself.
  for (const [target, refusal] of [
    ['ftp://files.example.test/pub/x', /Only http and https addresses can be visited\./],
    ['http://user:pw@public.example.test/', /Addresses with a user name or password are not visited\./],
    ['https://assistants.example.test/approval_links/secret-token', /Approval links/]
  ]) {
    const requested = [];
    const run = makeTool({
      lookup: PUBLIC_DNS,
      fetch: async url => {
        requested.push(url);
        if (requested.length === 1) return new Response(null, { status: 302, headers: { location: target } });
        return new Response('SECOND-REQUEST', { status: 200, headers: { 'content-type': 'text/plain' } });
      }
    });
    const result = await run({ url: 'https://start.example.test/hop' });
    assert.equal(result.isError, true, target);
    assert.match(textOf(result), refusal, target);
    assert.equal(requested.length, 1, `no second request for ${target}`);
  }

  // Direct web_fetch to an approval link is refused without making any HTTP request.
  let directFetched = 0;
  const runBlocked = makeTool({ lookup: PUBLIC_DNS, fetch: async () => { directFetched++; return new Response('nope'); } });
  const directResult = await runBlocked({ url: 'https://assistants.example.test/approval_links/secret-token' });
  assert.equal(directResult.isError, true);
  assert.match(textOf(directResult), /Approval links/);
  assert.equal(directFetched, 0);

  // Safe public redirect succeeds and reports the final URL
  const runOk = makeTool({
    lookup: PUBLIC_DNS,
    fetch: redirectAwareFetch(async (url, init) => {
      assert.equal(init.redirect, 'manual');
      if (url === 'https://old.example.test/a') return new Response(null, { status: 302, headers: { location: 'https://new.example.test/b' } });
      return new Response('Moved cleanly.', { status: 200, headers: { 'content-type': 'text/plain' } });
    })
  });
  const okRes = await runOk({ url: 'https://old.example.test/a' });
  assert.equal(okRes.isError, undefined);
  assert.match(textOf(okRes), /Fetched https:\/\/new\.example\.test\/b/);
  assert.match(textOf(okRes), /Moved cleanly\./);

  // Redirect loop stops at 5 hops
  let hops = 0;
  const runLoop = makeTool({
    lookup: PUBLIC_DNS,
    fetch: redirectAwareFetch(async url => {
      hops++;
      // Bounded, so a missing redirect limit fails here rather than looping forever.
      if (hops > 20) throw new Error('mock redirect bound');
      return new Response(null, { status: 302, headers: { location: `https://loop.example.test/step-${hops}` } });
    })
  });
  const loopRes = await runLoop({ url: 'https://loop.example.test/start' });
  assert.equal(loopRes.isError, true);
  assert.match(textOf(loopRes), /too many/i);
  assert.equal(hops, 6, 'initial request plus 5 hops max');
});

// The connect options undici keeps for a dispatcher: its pinned lookup.
const pinnedLookupOf = dispatcher => {
  const options = Object.getOwnPropertySymbols(dispatcher).map(symbol => dispatcher[symbol])
    .find(value => value && typeof value === 'object' && value.connect && typeof value.connect.lookup === 'function');
  assert.ok(options, 'the dispatcher pins its lookup');
  return options.connect.lookup;
};
const lookupWith = (lookup, hostname, options) => new Promise(resolve =>
  lookup(hostname, options, (error, address, family) => resolve({ error, address, family })));

test('every hop connects only to the addresses its DNS check passed, on that host alone', async () => {
  const checked = [{ address: '93.184.216.34', family: 4 }, { address: '2606:2800:220:1::1', family: 6 }];
  const dispatchers = [];
  const run = makeTool({
    lookup: async host => host === 'second.example.test' ? [{ address: '93.184.216.35', family: 4 }] : checked,
    fetch: async (url, init) => {
      dispatchers.push({ host: new URL(url).hostname, dispatcher: init.dispatcher });
      if (dispatchers.length === 1) return new Response(null, { status: 302, headers: { location: 'https://second.example.test/b' } });
      return new Response('Pinned.', { status: 200, headers: { 'content-type': 'text/plain' } });
    }
  });
  const result = await run({ url: 'https://first.example.test/a' });
  assert.equal(result.isError, undefined);
  assert.equal(dispatchers.length, 2);
  for (const { dispatcher } of dispatchers) assert.ok(dispatcher instanceof Agent, 'each hop gets its own pinned dispatcher');
  assert.notEqual(dispatchers[0].dispatcher, dispatchers[1].dispatcher);

  const first = pinnedLookupOf(dispatchers[0].dispatcher);
  assert.deepEqual(await lookupWith(first, 'first.example.test', { all: true }), { error: null, address: checked, family: undefined });
  assert.deepEqual(await lookupWith(first, 'FIRST.example.test', {}), { error: null, address: '93.184.216.34', family: 4 });
  const other = await lookupWith(first, 'internal.example.test', { all: true });
  assert.match(other.error?.message ?? '', /Private and local addresses are not fetched\./, 'another host is refused');
  assert.equal(other.address, undefined);

  const second = pinnedLookupOf(dispatchers[1].dispatcher);
  assert.deepEqual(await lookupWith(second, 'second.example.test', { all: true }),
    { error: null, address: [{ address: '93.184.216.35', family: 4 }], family: undefined });
  assert.ok((await lookupWith(second, 'first.example.test', {})).error, 'a hop\'s pin does not answer the previous host');
});

// ---- Size cap & timeout -------------------------------------------------------------------------

test('streaming byte cap stops reading past 2 MB and cancels the stream', async () => {
  const chunkSize = 256 * 1024;
  let pulled = 0, cancelled = false;
  const body = new ReadableStream({
    pull(controller) {
      pulled++;
      if (pulled <= 8) controller.enqueue(Buffer.alloc(chunkSize, 'x'));
      else if (pulled <= 20) controller.enqueue(Buffer.from('PAST_CAP_MARKER' + 'y'.repeat(chunkSize)));
      else controller.close();
    },
    cancel() { cancelled = true; }
  });
  const run = makeTool({
    lookup: PUBLIC_DNS,
    fetch: async () => new Response(body, { status: 200, headers: { 'content-type': 'text/plain' } })
  });
  const result = await run({ url: 'https://huge.example.test/stream.txt' });
  assert.equal(result.isError, undefined);
  assert.equal(cancelled, true, 'stream must be cancelled once past 2 MB');
  assert.ok(pulled <= 10, `stopped reading at cap (pulled ${pulled})`);
  assert.doesNotMatch(textOf(result), /PAST_CAP_MARKER/);
});

// A clock the test moves: each timeout signal fires once the clock passes its deadline.
function fakeClock() {
  let now = 0;
  const timers = [];
  return {
    asked: [],
    timeoutSignal(ms) {
      this.asked.push(ms);
      const controller = new AbortController();
      timers.push({ at: now + ms, controller });
      return controller.signal;
    },
    advance(ms) {
      now += ms;
      for (const timer of timers) {
        if (timer.at <= now && !timer.controller.signal.aborted) timer.controller.abort(new DOMException('timed out', 'TimeoutError'));
      }
    }
  };
}
const settle = () => new Promise(resolve => setImmediate(resolve));
const hangsUntilAborted = signal => new Promise((_resolve, reject) =>
  signal.addEventListener('abort', () => reject(signal.reason), { once: true }));

test('timeout stops a stalled fetch cleanly on an injected clock', async () => {
  // Direct HTTP respects a short overall timeoutMs budget.
  const httpClock = fakeClock();
  const runHttp = makeTool({
    timeoutMs: 80,
    timeoutSignal: ms => httpClock.timeoutSignal(ms),
    lookup: PUBLIC_DNS,
    fetch: async (_url, init) => hangsUntilAborted(init.signal)
  });
  const pendingHttp = runHttp({ url: 'https://slow.example.test/hang' });
  try {
    for (let i = 0; i < 5; i++) await settle();
    assert.deepEqual(httpClock.asked, [80], 'direct fetch gets its 80 ms budget, not MAX_HTTP_TIMEOUT_MS');

    httpClock.advance(79);
    for (let i = 0; i < 5; i++) await settle();
    let httpFinished = false;
    pendingHttp.then(() => { httpFinished = true; });
    await settle();
    assert.equal(httpFinished, false, 'still fetching before its 80 ms budget expires');

    httpClock.advance(1);
    const result = await pendingHttp;
    assert.equal(result.isError, true);
    assert.match(textOf(result), /too long/i);
  } finally {
    for (let round = 0; round < 5; round++) {
      httpClock.advance(1_000_000_000);
      for (let i = 0; i < 5; i++) await settle();
    }
    await waitFor(pendingHttp.catch(() => {}), 1000, 'pending HTTP fetch did not settle');
  }

  // Gemini url_context and its direct fallback also respect a short overall timeoutMs budget.
  const providerClock = fakeClock();
  const seen = [];
  const runProvider = makeTool({
    provider: GOOGLE_AI_ULTRA_PROVIDER,
    modelId: 'gemini-4-neon',
    timeoutMs: 80,
    timeoutSignal: ms => providerClock.timeoutSignal(ms),
    credential: async id => id === GOOGLE_AI_ULTRA_PROVIDER ? { type: 'api_key', key: 'example-grant' } : undefined,
    reserve: async () => ({ allowed: true }),
    lookup: PUBLIC_DNS,
    fetch: async (url, init) => {
      seen.push(url.includes('interactions:createPerUserQuota') ? 'gemini' : 'direct');
      return hangsUntilAborted(init.signal);
    }
  });
  const pendingProvider = runProvider({ url: 'https://slow.example.test/provider-hang' });
  try {
    for (let i = 0; i < 5; i++) await settle();
    assert.deepEqual(seen, ['gemini']);
    assert.deepEqual(providerClock.asked, [80], 'Gemini gets its 80 ms budget, not MAX_PROVIDER_TIMEOUT_MS');

    providerClock.advance(80);
    for (let i = 0; i < 5; i++) await settle();
    assert.deepEqual(seen, ['gemini', 'direct']);
    assert.deepEqual(providerClock.asked, [80, 80], 'fallback direct fetch also gets its 80 ms budget');

    providerClock.advance(80);
    const result = await pendingProvider;
    assert.equal(result.isError, true);
    assert.match(textOf(result), /too long/i);
  } finally {
    for (let round = 0; round < 5; round++) {
      providerClock.advance(1_000_000_000);
      for (let i = 0; i < 5; i++) await settle();
    }
    await waitFor(pendingProvider.catch(() => {}), 1000, 'pending provider fetch did not settle');
  }
});

test('a long request budget is capped: 60 s for Gemini, then 30 s for the direct read, on an injected clock', async () => {
  const clock = fakeClock();
  const seen = [];
  const run = makeTool({
    provider: GOOGLE_AI_ULTRA_PROVIDER,
    modelId: 'gemini-4-neon',
    timeoutMs: 600_000,
    timeoutSignal: ms => clock.timeoutSignal(ms),
    credential: async id => id === GOOGLE_AI_ULTRA_PROVIDER ? { type: 'api_key', key: 'example-grant' } : undefined,
    reserve: async () => ({ allowed: true }),
    lookup: PUBLIC_DNS,
    fetch: async (url, init) => {
      seen.push(url.includes('interactions:createPerUserQuota') ? 'gemini' : 'direct');
      return hangsUntilAborted(init.signal);
    }
  });
  const pending = run({ url: 'https://slow.example.test/page' });
  try {
    for (let i = 0; i < 5; i++) await settle();
    assert.deepEqual(seen, ['gemini']);
    assert.deepEqual(clock.asked, [60_000], 'Gemini gets at most 60 s, not the 600 s asked');

    clock.advance(60_000);
    for (let i = 0; i < 5; i++) await settle();
    assert.deepEqual(seen, ['gemini', 'direct'], 'the 60 s cap ended Gemini and the page is read directly');
    assert.deepEqual(clock.asked, [60_000, 30_000], 'the direct read gets at most 30 s');

    clock.advance(29_999);
    for (let i = 0; i < 5; i++) await settle();
    let finished = false;
    pending.then(() => { finished = true; });
    await settle();
    assert.equal(finished, false, 'still reading before its 30 s');

    clock.advance(1);
    const result = await pending;
    assert.equal(result.isError, true);
    assert.match(textOf(result), /too long/i);
  } finally {
    // Fire every timer, including ones a fallback starts after the first advance; never wait unbounded.
    for (let round = 0; round < 5; round++) {
      clock.advance(1_000_000_000);
      for (let i = 0; i < 5; i++) await settle();
    }
    await waitFor(pending.catch(() => {}), 1000, 'pending capped fetch did not settle');
  }
});

// ---- Runtime wiring & capability exposure -------------------------------------------------------

test('web_fetch is exposed under web_search capability (even without a computer), hidden without it, and reserved as a sidecar tool', async t => {
  assert.ok(SIDECAR_TOOL_NAMES.includes('web_fetch'), 'web_fetch in SIDECAR_TOOL_NAMES');
  assert.ok(ownToolNames({ capabilities: ['web_search'] }).includes('web_fetch'), 'web_fetch in ownToolNames for web_search');
  assert.equal(ownToolNames({ capabilities: [] }).includes('web_fetch'), false);

  const fetched = [];
  const provider = scriptedProvider([
    toolUse('web_fetch', { url: 'https://docs.example.test/intro' }, 'toolu_f1'),
    message('Read it.'),
    message('No web tools.')
  ], { provider: 'anthropic' });

  const f = await runtimeFixture(t, provider, {
    model: { provider: 'anthropic', modelId: 'scripted' },
    lookup: PUBLIC_DNS,
    fetch: async url => {
      fetched.push(url);
      return new Response('<html><head><title>Intro</title></head><body><p>Welcome.</p></body></html>',
        { status: 200, headers: { 'content-type': 'text/html' } });
    }
  });

  // With web_search capability and NO computer: web_fetch is exposed and executes
  await wait(f.runtime, await f.runtime.submit(f.id, { ...scope, requestId: 'with-cap', content: 'read intro',
    definition: definition({ model: 'anthropic/scripted', capabilities: ['web_search'] }) }));
  const toolsOn = (await (await f.runtime.harness.conversation(f.id, ctx)).agent(ctx)).tools.map(tool => tool.name);
  assert.ok(toolsOn.includes('web_fetch'), `expected web_fetch in ${toolsOn}`);
  assert.ok(toolsOn.includes('web_search'));
  assert.deepEqual(fetched, ['https://docs.example.test/intro']);
  const toolResult = (await f.runtime.entries(f.id, scope)).entries.find(e => e.role === 'toolResult' && e.toolName === 'web_fetch');
  assert.match(toolResult.content, /Title: Intro/);
  assert.match(toolResult.content, /Welcome\./);

  // Without web_search capability: web_fetch is not exposed
  await wait(f.runtime, await f.runtime.submit(f.id, { ...scope, requestId: 'without-cap', content: 'hi',
    definition: definition({ model: 'anthropic/scripted', capabilities: [] }) }));
  const toolsOff = (await (await f.runtime.harness.conversation(f.id, ctx)).agent(ctx)).tools.map(tool => tool.name);
  assert.equal(toolsOff.includes('web_fetch'), false, 'web_fetch absent without web_search capability');

  // Rails cannot declare a tool named web_fetch
  await assert.rejects(f.runtime.submit(f.id, { ...scope, requestId: 'clash', content: 'x',
    definition: definition({ model: 'anthropic/scripted', tools: [{ name: 'web_fetch', description: 'x', parameters: { type: 'object' } }] }) }),
  /invalid_tools/);
});

test('end-to-end runtime on google-ai-ultra records web_fetch usage in UsageDoc', async t => {
  const targetUrl = 'https://docs.example.test/ultra';
  const provider = scriptedProvider([
    toolUse('web_fetch', { url: targetUrl, query: 'Summarize' }, 'toolu_u1'),
    message('Done.')
  ], { provider: GOOGLE_AI_ULTRA_PROVIDER });

  const f = await runtimeFixture(t, provider, {
    model: { provider: GOOGLE_AI_ULTRA_PROVIDER, modelId: 'scripted' },
    credential: async id => id === GOOGLE_AI_ULTRA_PROVIDER ? { type: 'api_key', key: 'example-grant' } : undefined,
    lookup: PUBLIC_DNS,
    fetch: async url => {
      assert.equal(url, 'https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota');
      return geminiUrlContextSuccess({ url: targetUrl, answer: 'Ultra summary.', title: 'Ultra Page' });
    }
  });
  const before = nonLocalAttempts();
  await wait(f.runtime, await f.runtime.submit(f.id, { ...scope, requestId: 'ultra-fetch', content: 'read it',
    definition: definition({ model: `${GOOGLE_AI_ULTRA_PROVIDER}/scripted`, capabilities: ['web_search'] }) }));

  const result = (await f.runtime.entries(f.id, scope)).entries.find(e => e.role === 'toolResult' && e.toolName === 'web_fetch');
  assert.match(result.content, /Ultra summary\./);
  assert.match(result.content, /\[Ultra Page\]\(https:\/\/docs\.example\.test\/ultra\)/);
  const usage = await f.runtime.harness.snapshot(UsageDoc, f.id, ctx);
  assert.equal(usage.tools.web_fetch.input, 800);
  assert.equal(usage.tools.web_fetch.cacheRead, 100);
  assert.equal(usage.tools.web_fetch.output, 70);
  assert.equal(nonLocalAttempts(), before);
});
