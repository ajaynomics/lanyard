// Google AI Ultra plan sign-in, ported directly from pi 1.9.1
// (packages/ai/src/auth/oauth/google-ai-ultra.ts and
// packages/coding-agent/src/core/client-identity.ts): Google OAuth for a
// Desktop app client with loopback redirect, PKCE (S256), OpenID nonce check,
// and DPoP (RFC 9449). Google binds the refresh token to an ES256 key pair
// created on this machine; every call to the token endpoint carries a DPoP
// proof signed with that key. Model calls use the access token as a plain
// Bearer token, without DPoP.
//
// The client itself, a Desktop app's id and secret, is the install's setting
// (GOOGLE_AI_ULTRA_CLIENT_ID and GOOGLE_AI_ULTRA_CLIENT_SECRET), never in this
// repository. Loopback redirect, PKCE and DPoP protect the sign-in.
import { boundedJson } from './anthropic-oauth.mjs';

// Both settings, or neither: undefined, and the plan is not offered.
export function googleAiUltraClient(clientId, clientSecret) {
  const given = [clientId, clientSecret].map(value => typeof value === 'string' && value.trim() !== '');
  if (!given[0] && !given[1]) return undefined;
  if (!given[0] || !given[1]) throw new Error('google_ai_ultra_client_incomplete');
  return Object.freeze({ clientId: clientId.trim(), clientSecret: clientSecret.trim() });
}

export const GOOGLE_AI_ULTRA_OAUTH = Object.freeze({
  authorizeUrl: 'https://accounts.google.com/o/oauth2/v2/auth',
  tokenUrl: 'https://oauth2.googleapis.com/token',
  quotaScope: 'https://www.googleapis.com/auth/generative-language.peruserquota',
  scopes: 'openid email profile https://www.googleapis.com/auth/generative-language.peruserquota',
  callbackPath: '/oauth2callback',
  redirectUri: 'http://127.0.0.1:51121/oauth2callback',
  termsUrl: 'https://ai.google.dev/gemini-api/terms#unpaid-services',
  termsNotice: "Requests on the Google AI Ultra plan follow Google's Unpaid Services terms: Google may log and review prompts and responses.",
});

export const MAX_TOKEN_LIFETIME_MS = 31 * 86400 * 1000;
const TOKEN = /^[!-~]{10,16384}$/;
const encoder = new TextEncoder();

function base64url(bytes) {
  return Buffer.from(new Uint8Array(bytes)).toString('base64url');
}

function randomToken(byteLength) {
  return base64url(crypto.getRandomValues(new Uint8Array(byteLength)));
}

export async function createDpopKey() {
  const { privateKey } = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign']);
  const { kty, crv, x, y, d } = await crypto.subtle.exportKey('jwk', privateKey);
  if (!kty || !crv || !x || !y || !d) throw Error('Failed to export DPoP key');
  return { kty, crv, x, y, d };
}

/**
 * Sign a DPoP proof for the token endpoint. WebCrypto ECDSA signatures are raw
 * R||S (64 bytes), the format Google requires; DER signatures are rejected.
 */
export async function createDpopProof(key, claims, now = Date.now) {
  const { kty, crv, x, y } = key;
  const header = { typ: 'dpop+jwt', alg: 'ES256', jwk: { kty, crv, x, y } };
  const { iat = Math.floor(now() / 1000), ...rest } = claims;
  const payload = { ...rest, htm: 'POST', htu: GOOGLE_AI_ULTRA_OAUTH.tokenUrl, iat };
  const input = `${base64url(encoder.encode(JSON.stringify(header)))}.${base64url(encoder.encode(JSON.stringify(payload)))}`;
  const signingKey = await crypto.subtle.importKey('jwk', key, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  const signature = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, signingKey, encoder.encode(input));
  return `${input}.${base64url(signature)}`;
}

function validDpopKey(key) {
  return !!key && key.kty === 'EC' && key.crv === 'P-256'
    && [key.x, key.y, key.d].every(v => typeof v === 'string' && v.length > 0 && v.length <= 256);
}

function usable(c, now) {
  return !!c && typeof c.access === 'string' && TOKEN.test(c.access)
    && typeof c.refresh === 'string' && TOKEN.test(c.refresh)
    && Number.isSafeInteger(c.expires) && c.expires <= now + MAX_TOKEN_LIFETIME_MS
    && validDpopKey(c.dpopKey)
    && (c.dpopNonce === undefined || (typeof c.dpopNonce === 'string' && c.dpopNonce.length > 0 && c.dpopNonce.length <= 4096));
}

/** Also used at the custody boundary; discard every unrecognised provider field. */
export function validateGoogleAiUltraCredential(value, now = Date.now()) {
  if (!usable(value, now) || value.expires <= now + 60000) throw Error('Invalid subscription credential');
  const { kty, crv, x, y, d } = value.dpopKey;
  return {
    access: value.access,
    refresh: value.refresh,
    expires: value.expires,
    dpopKey: { kty, crv, x, y, d },
    ...(value.dpopNonce ? { dpopNonce: value.dpopNonce } : {}),
  };
}

/**
 * What the owner pastes: the final callback URL from the browser address bar
 * (Google's remote-host "Option B"), its query string, or `code#state`.
 */
export function parseCompletion(pasted) {
  const value = typeof pasted === 'string' ? pasted.trim() : '';
  if (!value || value.length > 16384) return null;
  let params;
  if (/^https?:\/\//i.test(value)) {
    try { params = new URL(value).searchParams; } catch { return null; }
  } else if (value.includes('#')) {
    const [code, state, ...rest] = value.split('#');
    return rest.length === 0 && code && state ? { code, state } : null;
  } else if (value.includes('code=') || value.includes('error=')) {
    params = new URLSearchParams(value.replace(/^\?/, ''));
  } else return null;
  if (params.get('error')) return null;
  const code = params.get('code'), state = params.get('state');
  return code && state ? { code, state } : null;
}

/** Check the ID token's issuer, audience, expiry and nonce, as Google's docs require. */
function checkIdToken(idToken, expectedNonce, clientId, now) {
  if (typeof idToken !== 'string' || !idToken) throw Error('Google sign-in returned no ID token');
  const claims = JSON.parse(Buffer.from(idToken.split('.')[1] ?? '', 'base64url').toString('utf8'));
  const issuerOk = claims.iss === 'https://accounts.google.com' || claims.iss === 'accounts.google.com';
  const notExpired = (claims.exp ?? 0) * 1000 > now - 60_000;
  if (!issuerOk || claims.aud !== clientId || claims.nonce !== expectedNonce || !notExpired) {
    throw Error('Google sign-in returned an ID token that failed validation');
  }
}

function accessExpiry(body, now) {
  const seconds = body.expires_in === undefined ? 3599 : body.expires_in;
  if (!Number.isSafeInteger(seconds) || seconds < 61 || seconds > MAX_TOKEN_LIFETIME_MS / 1000) {
    throw Error('Invalid token expiry');
  }
  return now + seconds * 1000;
}

/** Lazy: construction never creates a login URL or performs IO. No discovery or endpoint override. */
export function googleAiUltraOAuthProtocol({
  client,
  redirectUri = GOOGLE_AI_ULTRA_OAUTH.redirectUri,
  dispatch = globalThis.fetch,
  now = Date.now,
}) {
  async function postToken(params, dpop) {
    const response = await dispatch(GOOGLE_AI_ULTRA_OAUTH.tokenUrl, {
      method: 'POST',
      redirect: 'manual',
      signal: AbortSignal.timeout(30_000),
      headers: { 'Content-Type': 'application/x-www-form-urlencoded', Accept: 'application/json', DPoP: dpop },
      body: new URLSearchParams({ ...params, client_id: client.clientId, client_secret: client.clientSecret }),
    });
    let body;
    try {
      body = await boundedJson(response, 65536);
    } catch (error) {
      console.error(`google-ai-ultra-oauth: invalid token JSON (HTTP ${response.status}: ${error?.name ?? 'Error'})`);
      body = { error: `HTTP ${response.status}` };
    }
    const serverTime = Date.parse(response.headers.get('date') ?? '');
    return {
      status: response.status,
      body: body && typeof body === 'object' ? body : {},
      nonce: response.headers.get('dpop-nonce') ?? undefined,
      serverTime: Number.isNaN(serverTime) ? undefined : Math.floor(serverTime / 1000),
    };
  }

  async function postRefresh(refreshToken, dpopKey, claims) {
    const proof = await createDpopProof(dpopKey, { jti: randomToken(24), ...claims }, now);
    return postToken({ grant_type: 'refresh_token', refresh_token: refreshToken }, proof);
  }

  return Object.freeze({
    authorize({ state, challenge, nonce }) {
      if (!/^[a-f0-9]{64}$/.test(state) || !/^[A-Za-z0-9_-]{43}$/.test(challenge) || !/^[a-f0-9]{64}$/.test(nonce)) {
        throw Error('Invalid OAuth start');
      }
      return GOOGLE_AI_ULTRA_OAUTH.authorizeUrl + '?' + new URLSearchParams({
        client_id: client.clientId,
        redirect_uri: redirectUri,
        response_type: 'code',
        scope: GOOGLE_AI_ULTRA_OAUTH.scopes,
        code_challenge: challenge,
        code_challenge_method: 'S256',
        state,
        nonce,
      });
    },
    async exchange({ code, verifier, nonce }) {
      try {
        const dpopKey = await createDpopKey();
        // The code-exchange proof uses the code's hash as jti; a random jti fails and burns the single-use code.
        const jti = base64url(await crypto.subtle.digest('SHA-256', encoder.encode(code)));
        const dpop = await createDpopProof(dpopKey, { jti }, now);
        const { status, body } = await postToken({
          grant_type: 'authorization_code',
          code,
          code_verifier: verifier,
          redirect_uri: redirectUri,
        }, dpop);
        if (status !== 200 || !body.access_token || !body.refresh_token) throw Object.assign(Error('http_error'), { status });
        if (!(body.scope ?? '').split(' ').includes(GOOGLE_AI_ULTRA_OAUTH.quotaScope)) throw Error();
        checkIdToken(body.id_token, nonce, client.clientId, now());
        return validateGoogleAiUltraCredential({
          access: body.access_token,
          refresh: body.refresh_token,
          expires: accessExpiry(body, now()),
          dpopKey,
        }, now());
      } catch (error) {
        console.error(`google-ai-ultra-oauth: token exchange failed (${error?.name ?? 'Error'}${Number.isInteger(error?.status) ? ` HTTP ${error.status}` : ''})`);
        throw Error('OAuth outcome unconfirmed; reconnect required; no replay');
      }
    },
    async refresh(refreshToken, credential) {
      try {
        const dpopKey = credential?.dpopKey;
        if (!validDpopKey(dpopKey)) throw Error();
        const proof = { ...(typeof credential.dpopNonce === 'string' && { nonce: credential.dpopNonce }) };
        let result = await postRefresh(refreshToken, dpopKey, proof);
        // Two rejections are fixed by retrying once each, in either order:
        // stale/missing nonce (`use_dpop_nonce`) and local clock ahead (`invalid_dpop_proof`).
        for (let retry = 0; retry < 2; retry++) {
          if (result.body.error === 'use_dpop_nonce' && result.nonce && proof.nonce !== result.nonce) {
            proof.nonce = result.nonce;
          } else if (result.body.error === 'invalid_dpop_proof' && proof.iat === undefined && result.serverTime) {
            proof.iat = result.serverTime;
          } else {
            break;
          }
          console.error(`google-ai-ultra-oauth: retrying refresh after ${result.body.error} (attempt ${retry + 1})`);
          result = await postRefresh(refreshToken, dpopKey, proof);
        }
        const { status, body, nonce } = result;
        if (status !== 200 || !body.access_token) throw Object.assign(Error('http_error'), { status });
        const dpopNonce = nonce ?? proof.nonce;
        return validateGoogleAiUltraCredential({
          access: body.access_token,
          refresh: typeof body.refresh_token === 'string' && body.refresh_token ? body.refresh_token : refreshToken,
          expires: accessExpiry(body, now()),
          dpopKey,
          ...(dpopNonce ? { dpopNonce } : {}),
        }, now());
      } catch (error) {
        console.error(`google-ai-ultra-oauth: token refresh failed (${error?.name ?? 'Error'}${Number.isInteger(error?.status) ? ` HTTP ${error.status}` : ''})`);
        throw Error('OAuth outcome unconfirmed; reconnect required; no replay');
      }
    },
    parse: parseCompletion,
    validate: validateGoogleAiUltraCredential,
    // A stored grant: an expired one may still be loaded for its refresh.
    readable: (c, t) => usable(c, t) && c.expires >= 0,
  });
}
