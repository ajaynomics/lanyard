// Claude through the install's AI gateway: a provider of its own, `gateway`,
// so an agent's model names who pays (`gateway/bedrock/…`), and the gateway
// never silently stands in for a subscription or a key, or they for it.
//
// One key for the install (GATEWAY_KEY), sent in the gateway's own `apikey`
// header (or GATEWAY_HEADER's), at one address (GATEWAY_URL); there is no key
// per workspace. Which workspaces may use it is Rails' to say (AiGateway,
// GATEWAY__WORKSPACE_IDS), where the model list is built and again at every
// request's access check (runtime.mjs reserveRequest): the sidecar's
// workspaceId is the agent's, so it cannot tell a workspace here.
//
// Its models are Claude's, from pi's own catalogue, so their limits and prices
// are the catalogue's, as `anthropic-api`'s are (claude-api-key.mjs): usage,
// the monthly ceiling and the usage page count them like any other. A gateway
// model the catalogue doesn't have is not offered.
import { createProvider } from '@earendil-works/pi-ai/models';
import { anthropicProvider } from '@earendil-works/pi-ai/providers/anthropic';
import { anthropicMessagesApi } from '@earendil-works/pi-ai/api/anthropic-messages.lazy';
import { AssistantMessageEventStream } from '@earendil-works/pi-ai';

export const GATEWAY_PROVIDER = 'gateway';
// The gateway's routes, by the catalogue model each serves.
export const GATEWAY_MODELS = Object.freeze({
  'bedrock/claude-haiku-5-5': 'claude-haiku-5-5',
  'bedrock/claude-sonnet-5-5': 'claude-sonnet-5-5',
  'bedrock/claude-opus-5-5': 'claude-opus-5-5'
});

// Both settings or neither: one alone is a mistake, said at boot.
export function gatewaySettings(url, key) {
  const given = [url, key].map(value => typeof value === 'string' && value.trim() !== '');
  if (!given[0] && !given[1]) return null;
  if (!given[0] || !given[1] || !validUrl(url) || !/^[\x21-\x7e]{8,512}$/.test(key)) throw new Error('gateway_settings_incomplete');
  return { baseUrl: url.trim().replace(/\/+$/, '').replace(/\/v1$/, ''), key };
}

// The key goes only over https; plain http only to this machine or a
// single-label name (a container beside it on the same Docker network).
function validUrl(value) {
  try {
    const url = new URL(value.trim());
    const local = ['localhost', '127.0.0.1', '[::1]'].includes(url.hostname) || /^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/i.test(url.hostname);
    return (url.protocol === 'https:' || (url.protocol === 'http:' && local)) && !url.username && !url.password && !url.search && !url.hash;
  } catch {
    return false;
  }
}

// What a gateway says when it wants a person at a browser: a redirect, or a
// web page, where the Messages API answers JSON or a stream.
export const GATEWAY_SIGN_IN = 'The AI gateway asked for a browser sign-in.';

// The key's header is `apikey` unless GATEWAY_HEADER names another; never
// x-api-key or Authorization, which never carry the gateway's key.
export function gatewayProvider(baseUrl, { header, catalogue = anthropicProvider().getModels() } = {}) {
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
    api: gatewayApi(anthropicMessagesApi())
  });
}

// Each request goes to exactly {base}/v1/messages, carries the key only in the
// gateway's header, and is never redirected: a sign-in page is said, not
// followed. The SDK words a failed fetch its own way ("Connection error."), so
// the turn's error is set to the sentence as it passes.
function gatewayApi(api) {
  const send = method => (model, context, options) => {
    let signIn = false;
    const fetch = async (input, init = {}) => {
      const url = new URL(input instanceof Request ? input.url : input);
      url.search = '';
      const headers = new Headers(init.headers);
      headers.delete('x-api-key');
      const response = await (options?.fetch ?? globalThis.fetch)(url, { ...init, headers, redirect: 'manual' });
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
    })().catch(error => outer.end({ role: 'assistant', content: [], api: model.api, provider: model.provider, model: model.id,
      usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
      stopReason: 'error', errorMessage: signIn ? GATEWAY_SIGN_IN : String(error?.message ?? error), timestamp: Date.now() }));
    return outer;
  };
  return { ...api, stream: send('stream'), streamSimple: send('streamSimple') };
}
