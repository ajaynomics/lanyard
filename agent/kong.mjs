import { AssistantMessageEventStream } from '@earendil-works/pi-ai';
import { createProvider } from '@earendil-works/pi-ai/models';
import { anthropicMessagesApi } from '@earendil-works/pi-ai/api/anthropic-messages.lazy';

export const KONG_PROVIDER = 'kong';

const EMPTY_USAGE = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };

const SHARED_COMPAT = {
  forceAdaptiveThinking: true,
  supportsTemperature: false,
  supportsMidConvoEffort: false,
  supportsMidConvoSystemMessages: false,
  supportsMidConvoToolChanges: false,
  supportsStrictTools: true
};

const SHARED_THINKING = {
  minimal: null,
  low: 'low',
  medium: 'medium',
  high: 'high',
  xhigh: 'xhigh',
  max: 'max'
};

export function cleanKongBaseUrl(baseUrl) {
  return String(baseUrl ?? '').trim().replace(/\/+$/, '').replace(/\/v1$/, '');
}

export function kongProvider(baseUrl) {
  const cleanBaseUrl = cleanKongBaseUrl(baseUrl || 'http://localhost');
  return createProvider({
    id: KONG_PROVIDER,
    name: 'Kong AI Gateway',
    baseUrl: cleanBaseUrl,
    auth: {
      apiKey: {
        name: 'Kong Virtual Key',
        resolve: async ({ credential, signal }) => {
          signal?.throwIfAborted?.();
          const apiKey = credential?.key;
          return apiKey
            ? { auth: { apiKey, headers: { apikey: apiKey } }, source: 'KONG_VIRTUAL_KEY' }
            : undefined;
        }
      }
    },
    models: [
      {
        type: 'chat',
        id: 'bedrock/claude-haiku-5-5',
        name: 'Claude Haiku 5.5 (Kong)',
        api: 'anthropic-messages',
        provider: KONG_PROVIDER,
        baseUrl: cleanBaseUrl,
        reasoning: true,
        input: ['text', 'image'],
        contextWindow: 1000000,
        maxTokens: 128000,
        thinkingLevelMap: SHARED_THINKING,
        compat: SHARED_COMPAT,
        cost: { input: 1.0, output: 5.0, cacheRead: 0.10, cacheWrite: 1.25 }
      },
      {
        type: 'chat',
        id: 'bedrock/claude-sonnet-5-5',
        name: 'Claude Sonnet 5.5 (Kong)',
        api: 'anthropic-messages',
        provider: KONG_PROVIDER,
        baseUrl: cleanBaseUrl,
        reasoning: true,
        input: ['text', 'image'],
        contextWindow: 1000000,
        maxTokens: 128000,
        thinkingLevelMap: SHARED_THINKING,
        compat: SHARED_COMPAT,
        cost: { input: 3.0, output: 15.0, cacheRead: 0.30, cacheWrite: 3.75 }
      },
      {
        type: 'chat',
        id: 'bedrock/claude-opus-5-5',
        name: 'Claude Opus 5.5 (Kong)',
        api: 'anthropic-messages',
        provider: KONG_PROVIDER,
        baseUrl: cleanBaseUrl,
        reasoning: true,
        input: ['text', 'image'],
        contextWindow: 1000000,
        maxTokens: 128000,
        thinkingLevelMap: SHARED_THINKING,
        compat: SHARED_COMPAT,
        cost: { input: 15.0, output: 75.0, cacheRead: 1.50, cacheWrite: 18.75 }
      }
    ],
    api: anthropicMessagesApi()
  });
}

// Wraps a pi-ai Models instance so kong/* requests resolve per-workspace
// Kong credentials (baseUrl + virtual key) from Rails before dispatch,
// falling back to the install's KONG_VIRTUAL_KEY / KONG_BASE_URL when the
// workspace has not configured its own. Fails closed on lookup errors.
export function wrapKongModels(models, scopeOf, lookupCredential, fallback = {}) {
  const dispatch = method => (model, context, opts = {}) => {
    if (model.provider !== KONG_PROVIDER) return models[method](model, context, opts);
    const out = new AssistantMessageEventStream();
    void (async () => {
      const scope = await scopeOf(opts.sessionId);
      if (!scope?.actorId || !scope?.workspaceId) throw new Error('scope_missing');
      const resolved = await lookupCredential(scope, opts.signal);
      let requestModel = model;
      let requestOpts = opts;
      if (resolved?.configured === true && resolved.apiKey && resolved.baseUrl) {
        const baseUrl = cleanKongBaseUrl(resolved.baseUrl);
        requestModel = { ...model, baseUrl };
        requestOpts = { ...opts, apiKey: resolved.apiKey, headers: { ...opts.headers, apikey: resolved.apiKey } };
      } else if (resolved?.configured === false) {
        if (!fallback?.apiKey) throw new Error('kong_credentials_missing');
        if (fallback.baseUrl) requestModel = { ...model, baseUrl: cleanKongBaseUrl(fallback.baseUrl) };
      } else {
        throw new Error('kong_credentials_unavailable');
      }
      const source = models[method](requestModel, context, requestOpts);
      for await (const event of source) out.push(event);
      out.end(await source.result());
    })().catch(error => {
      const message = { role: 'assistant', content: [], api: model.api, provider: model.provider, model: model.id,
        usage: EMPTY_USAGE, stopReason: 'error', errorMessage: String(error?.message ?? error), timestamp: Date.now() };
      out.push({ type: 'error', reason: 'error', error: message });
      out.end(message);
    });
    return out;
  };
  const overrides = { stream: dispatch('stream'), streamSimple: dispatch('streamSimple') };
  overrides.complete = async (...args) => overrides.stream(...args).result();
  overrides.completeSimple = async (...args) => overrides.streamSimple(...args).result();
  return new Proxy(models, {
    get(target, key) {
      const value = overrides[key] ?? target[key];
      return typeof value === 'function' && !overrides[key] ? value.bind(target) : value;
    }
  });
}
