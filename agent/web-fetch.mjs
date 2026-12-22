import { lookup as dnsLookup } from 'node:dns/promises';
import { isIP } from 'node:net';
import { Agent } from 'undici';
import { defineExtension, defineTool } from '@earendil-works/pi-durable';
import { calculateCost } from '@earendil-works/pi-ai/models';
import { formatUserAgent } from '@earendil-works/pi-ai/utils/identity';
import { publicAddress } from './ai-gateway.mjs';
import { publicUrl, pageText } from './browser.mjs';
import { GOOGLE_AI_ULTRA_PROVIDER, googleAiUltraSubscriptionProvider } from './google-ai-ultra-subscription.mjs';
import { formatError } from './error-code.mjs';

// Web fetch: read a public web page (HTML, text, Markdown, JSON or XML) without
// launching a browser. On Google AI Ultra models it tries Gemini's native
// `url_context` first and falls back to a direct lightweight HTTP fetch whenever
// `url_context` fails or the grant is unavailable; all other models use the
// direct HTTP fetch. Direct fetches enforce strict SSRF guards: public URLs
// only, DNS checked against private/reserved IP ranges (and pinned to the
// checked addresses on every hop), manual redirects checked at every
// hop, a bounded timeout, and a streaming byte cap.
export const WEB_FETCH_EXTENSION = 'omakase.web-fetch';
export const FETCH_MODEL = 'gemini-3.5-flash-lite';
export const MAX_BYTES = 2 * 1024 * 1024;
export const MAX_TEXT = 6000;
export const MAX_REDIRECTS = 5;

const MAX_HTTP_TIMEOUT_MS = 30_000;
const MAX_PROVIDER_TIMEOUT_MS = 60_000;
const MAX_CITATIONS = 8;
const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);
const ADDRESS_REFUSED = 'Private and local addresses are not fetched.';

class FetchError extends Error {}

// Rejects any non-public IPv4, IPv6, IPv4-mapped IPv6 or scoped link-local
// address (with `%zone`), reusing ai-gateway.mjs's audited BlockList.
export function isPublicIp(address) {
  return typeof address === 'string' && !address.includes('%') && publicAddress(address);
}

async function resolvePublic(hostname, lookup) {
  const literal = hostname.replace(/^\[|\]$/g, '');
  const family = isIP(literal);
  if (family) {
    if (!isPublicIp(literal)) throw new FetchError(ADDRESS_REFUSED);
    return [{ address: literal, family }];
  }
  let records;
  try {
    records = await lookup(hostname, { all: true });
  } catch {
    throw new FetchError('Could not resolve that web address.');
  }
  if (!Array.isArray(records) || !records.length || !records.every(each => isPublicIp(each?.address))) {
    throw new FetchError(ADDRESS_REFUSED);
  }
  return records;
}

// Pins an undici connection to the exact public addresses already checked by
// resolvePublic so a second lookup cannot rebind to a private IP.
function pinnedDispatcher(expectedHost, records) {
  return new Agent({
    connect: {
      lookup: (hostname, options, callback) => {
        if (hostname.toLowerCase() !== expectedHost.toLowerCase()) return callback(new Error(ADDRESS_REFUSED));
        return options?.all ? callback(null, records) : callback(null, records[0].address, records[0].family);
      }
    }
  });
}

// Server-sent events, one parsed `data:` JSON object at a time.
async function* parseSse(response) {
  if (!response.body) return;
  const decoder = new TextDecoder();
  let buffer = '';
  const parseBlock = block => {
    const data = block.split(/\r?\n/).filter(line => line.startsWith('data:')).map(line => line.slice(5).trimStart()).join('\n');
    if (!data || data === '[DONE]') return undefined;
    try { return JSON.parse(data); } catch { return undefined; }
  };
  for await (const chunk of response.body) {
    buffer += decoder.decode(chunk, { stream: true });
    let end;
    while ((end = buffer.search(/\r?\n\r?\n/)) >= 0) {
      const event = parseBlock(buffer.slice(0, end));
      buffer = buffer.slice(end).replace(/^\r?\n\r?\n/, '');
      if (event !== undefined) yield event;
    }
  }
  const tail = parseBlock(buffer + decoder.decode());
  if (tail !== undefined) yield tail;
}

function usageOf(raw, model) {
  const cacheRead = raw.total_cached_tokens ?? 0;
  const thought = raw.total_thought_tokens ?? 0;
  const input = Math.max(0, (raw.total_input_tokens ?? 0) - cacheRead);
  const output = (raw.total_output_tokens ?? 0) + thought;
  const totalTokens = raw.total_tokens ?? (input + output + cacheRead);
  const usage = { input, output, cacheRead, cacheWrite: 0, totalTokens,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
  return model?.cost ? { ...usage, cost: calculateCost(model, usage) } : usage;
}

function formatCitations(citations) {
  const links = new Map();
  for (const source of citations) {
    if (typeof source?.url !== 'string' || !/^https?:\/\//.test(source.url) || links.has(source.url)) continue;
    links.set(source.url, (source.title || new URL(source.url).hostname).replace(/[[\]]/g, ''));
  }
  return [...links].slice(0, MAX_CITATIONS).map(([url, title]) => `- [${title}](${url})`);
}

const fetchPrompt = (url, query) => query?.trim()
  ? `Read ${url} and answer concisely from its contents, citing the page:\n\n${query.trim()}`
  : `Read ${url} and return its title and main content clearly and concisely.`;

// Mode A: Gemini Interactions native url_context on Google AI Ultra.
// Returns { ok: false, usage } whenever url_context did not succeed so the
// caller falls back cleanly to Mode B.
export async function fetchGeminiUrlContext({ url, query, token, fetch = globalThis.fetch, signal }) {
  const model = googleAiUltraSubscriptionProvider().getModels().find(candidate => candidate.id === FETCH_MODEL);
  const endpoint = `${(model?.baseUrl ?? 'https://generativelanguage.googleapis.com/v1beta').replace(/\/+$/, '')}/interactions:createPerUserQuota`;
  const response = await fetch(endpoint, {
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      accept: 'text/event-stream',
      authorization: `Bearer ${token}`,
      'user-agent': formatUserAgent()
    },
    body: JSON.stringify({
      model: FETCH_MODEL,
      store: false,
      stream: true,
      tools: [{ type: 'url_context' }],
      generation_config: { thinking_level: 'low', max_output_tokens: 4096 },
      input: [{ type: 'user_input', content: [{ type: 'text', text: fetchPrompt(url, query) }] }]
    }),
    signal
  });
  if (!response.ok) {
    await response.body?.cancel().catch(() => {});
    return { ok: false };
  }
  let text = '', usage, completed = false, urlError = false;
  const citations = [], urlResults = [];
  const recordUrlResult = payload => {
    if (payload?.is_error) urlError = true;
    if (Array.isArray(payload?.result)) urlResults.push(...payload.result);
  };
  const recordAnnotations = list => {
    for (const item of list ?? []) {
      if (item?.type === 'url_citation' && typeof item.url === 'string') citations.push(item);
    }
  };
  for await (const event of parseSse(response)) {
    if (event.event_type === 'error') return { ok: false, usage };
    if (event.event_type === 'step.start') {
      const step = event.step;
      if (step?.type === 'url_context_result') recordUrlResult(step);
      else if (step?.type === 'model_output' && Array.isArray(step.content)) {
        for (const block of step.content) {
          if (block?.type === 'text') { text += block.text ?? ''; recordAnnotations(block.annotations); }
        }
      }
    } else if (event.event_type === 'step.delta') {
      const delta = event.delta;
      if (delta?.type === 'url_context_result') recordUrlResult(delta);
      else if (delta?.type === 'text') text += delta.text ?? '';
      else if (delta?.type === 'text_annotation_delta') recordAnnotations(delta.annotations);
    } else if (event.event_type === 'interaction.completed') {
      completed = true;
      const interaction = event.interaction ?? {};
      if (interaction.usage) usage = usageOf(interaction.usage, model);
      for (const step of interaction.outputs ?? []) {
        if (step?.type === 'url_context_result') recordUrlResult(step);
      }
      if (interaction.status && !['completed', 'incomplete'].includes(interaction.status)) return { ok: false, usage };
      break;
    }
  }
  const ok = completed && !urlError && urlResults.length > 0 &&
    urlResults.every(item => item?.status === 'success') && text.trim().length > 0;
  return ok ? { ok: true, text: text.trim(), citations, usage } : { ok: false, usage };
}

function classifyMediaType(header) {
  const mediaType = (header ?? '').split(';')[0].trim().toLowerCase();
  if (!mediaType) return { kind: 'unknown', mediaType };
  if (mediaType === 'text/html' || mediaType === 'application/xhtml+xml') return { kind: 'html', mediaType };
  if (mediaType.startsWith('text/') || mediaType === 'application/json' || mediaType.endsWith('+json') ||
      mediaType === 'application/xml' || mediaType.endsWith('+xml') ||
      ['application/javascript', 'application/yaml', 'application/x-yaml', 'application/toml'].includes(mediaType)) {
    return { kind: 'text', mediaType };
  }
  return { kind: 'binary', mediaType };
}

async function readCapped(response, maxBytes) {
  if (!response.body) return { bytes: Buffer.alloc(0), truncated: false };
  const reader = response.body.getReader();
  const chunks = [];
  let total = 0, truncated = false;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      const chunk = value instanceof Uint8Array ? value : Buffer.from(value);
      if (total + chunk.byteLength > maxBytes) {
        const keep = maxBytes - total;
        if (keep > 0) chunks.push(chunk.subarray(0, keep));
        total = maxBytes;
        truncated = true;
        await reader.cancel().catch(() => {});
        break;
      }
      chunks.push(chunk);
      total += chunk.byteLength;
    }
  } finally {
    reader.releaseLock();
  }
  return { bytes: Buffer.concat(chunks, total), truncated };
}

function formatBody(url, kind, mediaType, bytes, truncated) {
  if (kind === 'unknown' && bytes.includes(0)) {
    throw new FetchError('This address returned binary content, which web_fetch cannot read. Only web pages, plain text, Markdown, JSON and XML are supported.');
  }
  const raw = new TextDecoder('utf-8', { fatal: false }).decode(bytes);
  const asHtml = kind === 'html' || (kind === 'unknown' && /^\s*<(?:!doctype|html)\b/i.test(raw));
  if (asHtml) {
    const { title, text } = pageText(raw);
    return `Fetched ${url}\nTitle: ${title || '(none)'}\n\n${text || '(no text found on the page)'}`;
  }
  const trimmed = raw.trim();
  const clipped = trimmed.length > MAX_TEXT ? `${trimmed.slice(0, MAX_TEXT)}…` : (truncated ? `${trimmed}…` : trimmed);
  return `Fetched ${url}\n\n${clipped || '(empty response)'}`;
}

// Mode B: direct lightweight HTTP fetch with strict SSRF checks on every hop,
// manual redirect handling, bounded timeout and streaming byte cap.
export async function fetchPublicHttp({ url, fetch = globalThis.fetch, lookup = dnsLookup, signal, maxBytes = MAX_BYTES }) {
  let current = publicUrl(url);
  for (let hops = 0; ; hops++) {
    const host = new URL(current).hostname;
    const records = await resolvePublic(host, lookup);
    const dispatcher = pinnedDispatcher(host, records);
    let response;
    try {
      response = await fetch(current, {
        method: 'GET',
        redirect: 'manual',
        signal,
        headers: {
          accept: 'text/html,application/xhtml+xml,text/markdown,text/plain,application/json,application/xml;q=0.9,*/*;q=0.1',
          'user-agent': formatUserAgent()
        },
        dispatcher
      });
      if (REDIRECT_STATUSES.has(response.status)) {
        await response.body?.cancel().catch(() => {});
        if (hops >= MAX_REDIRECTS) throw new FetchError('The page redirected too many times.');
        const location = response.headers.get('location');
        if (!location) throw new FetchError('The page redirected without a destination.');
        let next;
        try { next = new URL(location, current).href; } catch { throw new FetchError('The page redirected to an invalid address.'); }
        current = publicUrl(next);
        continue;
      }
      if (!response.ok) {
        await response.body?.cancel().catch(() => {});
        throw new FetchError(`Could not fetch ${current} (the site answered HTTP ${response.status}).`);
      }
      const { kind, mediaType } = classifyMediaType(response.headers.get('content-type'));
      if (kind === 'binary') {
        await response.body?.cancel().catch(() => {});
        throw new FetchError(`This address returned ${mediaType}, which web_fetch cannot read. Only web pages, plain text, Markdown, JSON and XML are supported.`);
      }
      const { bytes, truncated } = await readCapped(response, maxBytes);
      return { url: current, text: formatBody(current, kind, mediaType, bytes, truncated) };
    } finally {
      await dispatcher.close().catch(() => {});
    }
  }
}

export function webFetchExtension({ credential, reserve, timeoutMs = MAX_HTTP_TIMEOUT_MS, fetch = globalThis.fetch, lookup = dnsLookup, maxBytes = MAX_BYTES,
  timeoutSignal = ms => AbortSignal.timeout(ms), log = line => console.error(line) } = {}) {
  const tool = defineTool({
    name: 'web_fetch',
    description: 'Fetch and read a public web page (HTML, plain text, Markdown, JSON or XML) without launching a browser. Use this first to read links, docs, articles and feeds; reserve visit_website for JavaScript-rendered pages, logged-in sessions or checking visual layout.',
    parameters: {
      type: 'object',
      additionalProperties: false,
      required: ['url'],
      properties: {
        url: { type: 'string', description: 'The full public http or https web address to fetch.' },
        query: { type: 'string', description: 'Optional question or focus when summarizing the page.' }
      }
    },
    replay: 'safe',
    execute: async (args, api, ctx) => {
      const fail = text => ({ output: [{ type: 'text', text }], isError: true });
      let url;
      try { url = publicUrl(args.url); } catch (error) { return fail(error.message); }

      let providerUsage;
      const route = (await api.agent(ctx))?.model;
      if (route?.provider === GOOGLE_AI_ULTRA_PROVIDER) {
        const token = await credential?.(GOOGLE_AI_ULTRA_PROVIDER).then(c => c?.key, error => {
          log(`sidecar: web_fetch credential lookup failed: ${formatError(error)}`);
          return undefined;
        });
        if (token) {
          let permission;
          try { permission = await reserve?.(api.conversationId, route); } catch (error) {
            log(`sidecar: web_fetch permission check failed: ${formatError(error)}`);
            permission = null;
          }
          // A handed own credential never falls back to the install's grant.
          if (permission && !permission.modelCredential) {
            const providerTimeout = timeoutSignal(Math.min(timeoutMs, MAX_PROVIDER_TIMEOUT_MS));
            const providerSignal = ctx.abortSignal ? AbortSignal.any([ctx.abortSignal, providerTimeout]) : providerTimeout;
            try {
              const found = await fetchGeminiUrlContext({ url, query: args.query, token, fetch, signal: providerSignal });
              if (found.usage) providerUsage = found.usage;
              if (found.ok) {
                const links = formatCitations(found.citations);
                const body = [found.text, ...(links.length ? ['', 'Sources:', ...links] : [])].join('\n');
                return { output: [{ type: 'text', text: `Fetched ${url}\n\n${body}` }], ...(found.usage ? { usage: found.usage } : {}) };
              }
            } catch (error) {
              if (ctx.abortSignal?.aborted) throw error;
              log(`sidecar: web_fetch provider fetch failed: ${formatError(error)}`);
              // Fall back cleanly to lightweight HTTP fetch.
            }
          }
        }
      }

      const timeout = timeoutSignal(Math.min(timeoutMs, MAX_HTTP_TIMEOUT_MS));
      const signal = ctx.abortSignal ? AbortSignal.any([ctx.abortSignal, timeout]) : timeout;
      try {
        const fetched = await fetchPublicHttp({ url, fetch, lookup, signal, maxBytes });
        return { output: [{ type: 'text', text: fetched.text }], ...(providerUsage ? { usage: providerUsage } : {}) };
      } catch (error) {
        if (ctx.abortSignal?.aborted) throw error;
        if (timeout.aborted) return fail('Web fetch took too long, so it stopped.');
        if (error instanceof FetchError || error?.message === 'That is not a web address.' ||
            error?.message === 'Only http and https addresses can be visited.' ||
            error?.message === 'Addresses with a user name or password are not visited.' ||
            error?.message === 'IP addresses are not visited; use a public name.' ||
            error?.message === 'Private and local addresses are not visited.' ||
            error?.message === 'Approval links cannot be visited by an agent.') {
          return fail(error.message);
        }
        return fail('Web fetch could not reach that address.');
      }
    }
  });
  return defineExtension({ name: WEB_FETCH_EXTENSION, tools: [tool] });
}
