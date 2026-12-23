// Claude through the install's AI gateway: a provider of its own, `gateway`,
// so an agent's model names who pays (`gateway/bedrock/…`), and the gateway
// never silently stands in for a subscription or a key, or they for it.
//
// One key for the install (GATEWAY_KEY), sent in the gateway's own `apikey`
// header (or GATEWAY_HEADER's), at one address (GATEWAY_URL). A workspace's
// own gateway is a credential of its own (runtime.mjs ownGateway). Which workspaces may use it is Rails' to say (AiGateway,
// GATEWAY__WORKSPACE_IDS), where the model list is built and again at every
// request's access check (runtime.mjs reserveRequest): the sidecar's
// workspaceId is the agent's, so it cannot tell a workspace here.
//
// Its models are Claude's, from pi's own catalogue, so their limits and prices
// are the catalogue's, as `anthropic-api`'s are (claude-api-key.mjs): usage,
// the monthly ceiling and the usage page count them like any other. A gateway
// model the catalogue doesn't have is not offered.
import { lookup as dnsLookup } from 'node:dns';
import { readFileSync } from 'node:fs';
import { BlockList, isIP } from 'node:net';
import { Agent } from 'undici';
import { createProvider } from '@earendil-works/pi-ai/models';
import { anthropicProvider } from '@earendil-works/pi-ai/providers/anthropic';
import { anthropicMessagesApi } from '@earendil-works/pi-ai/api/anthropic-messages.lazy';
import { AssistantMessageEventStream } from '@earendil-works/pi-ai';

export const GATEWAY_PROVIDER = 'gateway';
// The gateway's routes, by the catalogue model each serves:
// config/gateway-models.json, which Rails reads too (Credential.kinds_for).
export const GATEWAY_MODELS = Object.freeze(JSON.parse(readFileSync(new URL('../config/gateway-models.json', import.meta.url), 'utf8')));

// Both settings or neither: one alone is a mistake, said at boot.
export function gatewaySettings(url, key) {
  const given = [url, key].map(value => typeof value === 'string' && value.trim() !== '');
  if (!given[0] && !given[1]) return null;
  if (!given[0] || !given[1] || !validUrl(url) || !/^[\x21-\x7e]{8,512}$/.test(key)) throw new Error('gateway_settings_incomplete');
  return { baseUrl: url.trim().replace(/\/+$/, '').replace(/\/v1(?:\/messages)?$/, ''), key };
}

// The key goes only over https; plain http only to this machine or a
// single-label name (a container beside it on the same Docker network).
function validUrl(value) {
  try {
    const raw = value.trim();
    if (raw.includes('\\')) return false;
    const url = new URL(raw);
    const local = ['localhost', '127.0.0.1', '[::1]'].includes(url.hostname) || /^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/i.test(url.hostname);
    return (url.protocol === 'https:' || (url.protocol === 'http:' && local)) && !url.username && !url.password && !url.search && !url.hash && validPath(raw);
  } catch {
    return false;
  }
}

function validPath(raw) {
  const match = raw.match(/^[a-z]+:\/\/[^/?#]*([^?#]*)/i);
  const path = match ? match[1] : '';
  if (path === '' || path === '/') return true;
  if (path.length > 256 || path.includes('//')) return false;
  return path.replace(/^\/|\/$/g, '').split('/').every(segment => /^[A-Za-z0-9._~-]+$/.test(segment) && segment !== '.' && segment !== '..');
}

// A workspace's own gateway may name any host (Rails' Credential checks the
// name early), so the address it resolves to is checked where the socket
// connects, and the socket goes to that checked address: a name that answers
// a public address to one lookup and a private one to the next gets no second
// lookup. Refused: loopback, private, link-local, CGNAT, unique-local,
// unspecified, the ranges below, and IPv4-mapped IPv6 forms of any of those.
const NOT_PUBLIC = new BlockList();
// Also IETF protocol assignments (192.0.0/24), benchmarking (198.18/15),
// multicast, reserved and broadcast (224/4, 240/4); IPv6 multicast, NAT64 and
// 6to4, which can carry any IPv4 address, and the IPv4-compatible ::/96 (::7f00:1).
for (const [net, prefix] of [['0.0.0.0', 8], ['10.0.0.0', 8], ['100.64.0.0', 10], ['127.0.0.0', 8], ['169.254.0.0', 16],
  ['172.16.0.0', 12], ['192.0.0.0', 24], ['192.168.0.0', 16], ['198.18.0.0', 15], ['224.0.0.0', 4], ['240.0.0.0', 4]])
  NOT_PUBLIC.addSubnet(net, prefix, 'ipv4');
for (const [net, prefix] of [['::', 96], ['fe80::', 10], ['fc00::', 7], ['ff00::', 8], ['64:ff9b::', 96], ['2002::', 16]])
  NOT_PUBLIC.addSubnet(net, prefix, 'ipv6');

export const GATEWAY_ADDRESS_REFUSED = 'gateway_address_refused';

export function publicAddress(address) {
  const family = isIP(address);
  if (family === 4) return !NOT_PUBLIC.check(address, 'ipv4');
  if (family !== 6) return false;
  // ::ffff:127.0.0.1 and ::ffff:7f00:1 alike, as the URL parser writes either.
  const mapped = new URL(`http://[${address}]`).hostname.match(/^\[::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})\]$/);
  if (mapped) {
    const [high, low] = mapped.slice(1).map(hex => parseInt(hex, 16));
    return publicAddress([high >> 8, high & 255, low >> 8, low & 255].join('.'));
  }
  return !NOT_PUBLIC.check(address, 'ipv6');
}

// The dispatcher a workspace's gateway's requests go through: every address
// its name resolves to must be public, and the connection uses those.
export function publicOnlyDispatcher({ lookup = dnsLookup, allowed = publicAddress } = {}) {
  return new Agent({ connect: { lookup: (hostname, options, callback) => lookup(hostname, { ...options, all: true }, (error, found) => {
    if (error) return callback(error);
    if (!found.length || !found.every(each => allowed(each.address))) return callback(new Error(GATEWAY_ADDRESS_REFUSED));
    return options.all ? callback(null, found) : callback(null, found[0].address, found[0].family);
  }) } });
}

// What a gateway says when it wants a person at a browser: a redirect, or a
// web page, where the Messages API answers JSON or a stream.
export const GATEWAY_SIGN_IN = 'The AI gateway asked for a browser sign-in.';

// The key's header is `apikey` unless GATEWAY_HEADER names another; never
// x-api-key or Authorization, which never carry the gateway's key.
// `guard`: for a workspace's own gateway, { allowed } (publicAddress): the
// address check at connect (publicOnlyDispatcher); none for the install's.
export function gatewayProvider(baseUrl, { header, catalogue = anthropicProvider().getModels(), guard } = {}) {
  header = header?.trim() || 'apikey';
  if (!/^[a-z0-9-]{1,64}$/i.test(header) || ['x-api-key', 'authorization'].includes(header.toLowerCase())) throw new Error('gateway_settings_incomplete');
  const models = Object.entries(GATEWAY_MODELS).flatMap(([id, served]) => {
    const model = catalogue.find(each => each.id === served);
    return model ? [{ ...model, id, name: model.name ?? served, provider: GATEWAY_PROVIDER, baseUrl }] : [];
  });
  // pi-ai sends nothing without an API key, and the SDK puts one in
  // x-api-key: it gets a stand-in, and the request drops that header.
  return createProvider({
    id: GATEWAY_PROVIDER, name: 'AI gateway', baseUrl, models,
    auth: { apiKey: { name: 'AI gateway key', resolve: async ({ credential }) =>
      credential?.key ? { auth: { apiKey: 'gateway', headers: { [header]: credential.key } }, source: 'GATEWAY_KEY' } : undefined } },
    api: gatewayApi(anthropicMessagesApi(), guard && { allowed: guard.allowed ?? publicAddress, dispatcher: publicOnlyDispatcher(guard) })
  });
}

// Each request goes to exactly {base}/v1/messages, carries the key only in the
// gateway's header, and is never redirected: a sign-in page is said, not
// followed. The SDK words a failed fetch its own way ("Connection error."), so
// the turn's error is set to the sentence as it passes.
function gatewayApi(api, guard) {
  const send = method => (model, context, options) => {
    let signIn = false;
    const fetch = async (input, init = {}) => {
      const url = new URL(input instanceof Request ? input.url : input);
      url.search = '';
      const headers = new Headers(init.headers);
      headers.delete('x-api-key');
      // An address written in the URL is connected to with no lookup, so it is checked here.
      const literal = url.hostname.replace(/^\[|\]$/g, '');
      if (guard && isIP(literal) && !guard.allowed(literal)) throw new Error(GATEWAY_ADDRESS_REFUSED);
      const response = await (options?.fetch ?? globalThis.fetch)(url, { ...init, headers, redirect: 'manual',
        ...(guard ? { dispatcher: guard.dispatcher } : {}) });
      if ((response.status >= 300 && response.status < 400) || /text\/html/i.test(response.headers.get('content-type') ?? '')) {
        signIn = true;
        await response.body?.cancel();
        throw new Error(GATEWAY_SIGN_IN);
      }
      return response;
    };
    const inner = api[method](model, context, { ...options, fetch });
    const outer = new AssistantMessageEventStream();
    (async () => {
      let result;
      for await (const event of inner) {
        if (event.type === 'error' && signIn) event.error.errorMessage = GATEWAY_SIGN_IN;
        if (event.type === 'done') result = event.message; else if (event.type === 'error') result = event.error;
        outer.push(event);
      }
      outer.end(result ?? await inner.result());
    })().catch(error => {
      const message = { role: 'assistant', content: [], api: model.api, provider: model.provider, model: model.id,
        usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
        stopReason: 'error', errorMessage: signIn ? GATEWAY_SIGN_IN : String(error?.message ?? error), timestamp: Date.now() };
      outer.end(message);
    });
    return outer;
  };
  return { ...api, stream: send('stream'), streamSimple: send('streamSimple') };
}
