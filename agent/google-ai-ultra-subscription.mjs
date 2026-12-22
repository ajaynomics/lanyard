// Google Gemini models through a Google AI Ultra plan, as Pi does after
// `/login google-ai-ultra`: pi-ai's `google-ai-ultra` provider on the
// `google-interactions` API, unchanged, with the grant this application owns.
//
// Custody is the Claude and ChatGPT subscriptions' (subscription-credentials.mjs):
// the owner signs in once from Rails' owner console, the grant (including its
// ES256 DPoP key and nonce) is sealed with SUBSCRIPTION_VAULT_KEY in the
// subscriptions' file, each exchange and refresh is recorded before it is sent
// and never replayed.
//
// Model calls use the access token as a plain Bearer header (no DPoP), with
// pi-ai's own User-Agent (`pi/<version> (...)`).
import { createProvider } from '@earendil-works/pi-ai/models';
import { googleAiUltraProvider } from '@earendil-works/pi-ai/providers/google-ai-ultra';
import { googleInteractionsApi } from '@earendil-works/pi-ai/api/google-interactions.lazy';
import { DEFAULT_APPLICATION, SubscriptionCredentials, fileStorage } from './subscription-credentials.mjs';
import { googleAiUltraOAuthProtocol } from './google-ai-ultra-oauth.mjs';

export const GOOGLE_AI_ULTRA_PROVIDER = 'google-ai-ultra';

// The grant's custody: this install (AGENT_APPLICATION, application and
// principal both), this environment, and the provider, sealed in the shared
// subscriptions file apart from Claude's and ChatGPT's grants. `client` is the
// install's own OAuth client (googleAiUltraClient).
export function googleAiUltraCustody({ file, vaultKey, environment, application = DEFAULT_APPLICATION }, client) {
  return new SubscriptionCredentials({
    storage: fileStorage(file),
    vaultKey,
    enabled: true,
    protocol: googleAiUltraOAuthProtocol({ client }),
    scope: { application, environment, principal: application, provider: GOOGLE_AI_ULTRA_PROVIDER },
  });
}

// Pi's Google AI Ultra plan models and endpoint, authenticated only by the
// custody's Bearer access token (never Pi's own auth file or an environment
// variable). pi-ai takes a client only for its own sign-in, which is not used here.
export function googleAiUltraSubscriptionProvider() {
  const base = googleAiUltraProvider();
  return createProvider({
    id: GOOGLE_AI_ULTRA_PROVIDER,
    name: base.name,
    baseUrl: base.baseUrl,
    models: base.getModels(),
    auth: {
      apiKey: {
        name: 'Google AI Ultra plan',
        resolve: async ({ credential }) =>
          credential?.key ? { auth: { headers: { Authorization: `Bearer ${credential.key}` } }, source: 'Google AI Ultra plan' } : undefined,
      },
    },
    api: googleInteractionsApi(),
  });
}
