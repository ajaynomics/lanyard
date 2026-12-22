// Named Claude routes (docs/agent.md, "Claude routes"): several lenders'
// sockets (subscription-lending.mjs), each another account's Claude
// subscription, in the install's order. Calls go to the first that is not at
// its usage limit; an agent may name its own route, which then comes first.
//
// When a call is refused for the account's usage limit (HTTP 429), or the
// lender answers 503 `subscription_unavailable` or its socket is absent or
// refuses the connection, it is asked again on each
// next route in turn, each at most once, and calls stay on the one that answers until the first route's reset time (the
// 429's anthropic-ratelimit-unified-* headers, resetOf) or, with none given, until a later call tried on it
// every PROBE_MS succeeds (a lender's 503 or missing socket, every
// LENDER_RETRY_MS). With every route held, a call goes to the one that may
// answer soonest (`soonest`), never to the first by order alone. The same signals a person switching accounts by
// hand goes by; no usage endpoint is read, since the sockets lend no such
// thing.
//
// A route only picks a socket. Nothing here signs in, refreshes or reads a
// lender's sign-in: each lender keeps its own, as ever. The one exception is
// a route that is the install's own lend socket (`own`): that route uses the
// install's own grant directly, the custody it lends, rather than asking
// itself through the socket.
import { AssistantMessageEventStream } from '@earendil-works/pi-ai';
import { isAbsolute, resolve } from 'node:path';
import { borrowedCustody } from './subscription-lending.mjs';
import { formatError } from './error-code.mjs';

// How long a refused route is held before a call tries it again, with no
// reset time given: an account at its usage limit for a while, and a lender
// that is signed out, down or not listening only until it is back.
export const PROBE_MS = 15 * 60 * 1000;
export const LENDER_RETRY_MS = 30 * 1000;
export const REPEATED_REFUSAL_THRESHOLD = 3;
// Fixed markers carried across pi-durable's string errorMessage for typed
// route refusals, so failureReason and summaryFailureReason classify by type
// rather than matching provider prose.
export const USAGE_LIMIT_REFUSAL = 'usage_limit_refused';
export const CREDENTIAL_MISSING_REFUSAL = 'credential_missing';
export const TOKEN_REJECTED_REFUSAL = 'token_rejected';

export class RouteRefusalError extends Error {
  constructor(reason, code, message) {
    super(message);
    this.name = new.target.name;
    this.reason = reason;
    this.code = code;
  }
}

export class UsageLimitError extends RouteRefusalError {
  constructor(route) {
    super('rate_limited', USAGE_LIMIT_REFUSAL, `Claude route ${route} refused at usage limit, the last route this call may take`);
  }
}

export class CredentialMissingError extends RouteRefusalError {
  constructor(route) {
    super('credential_missing', CREDENTIAL_MISSING_REFUSAL, `Claude route ${route} has no sign-in`);
  }
}

export class TokenRejectedError extends RouteRefusalError {
  constructor(route, status) {
    super('credential_missing', TOKEN_REJECTED_REFUSAL, `Claude route ${route} token rejected with HTTP ${status}, the last route this call may take`);
    this.status = status;
  }
}
const NAME = /^[a-z][a-z0-9@.-]{0,31}$/;
const EMPTY_USAGE = Object.freeze({ input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } });

// "main=/srv/lending/main.sock,spare=/srv/lending/spare.sock", in order.
export function claudeRouteList(text) {
  const routes = String(text ?? '').split(',').map(entry => entry.trim()).filter(Boolean).map(entry => {
    const at = entry.indexOf('=');
    return { name: entry.slice(0, at).trim(), socketPath: entry.slice(at + 1).trim() };
  });
  if (!routes.length || routes.some(route => !NAME.test(route.name) || !isAbsolute(route.socketPath)) ||
    new Set(routes.map(route => route.name)).size !== routes.length) throw new Error('claude_routes_invalid');
  return routes;
}

export const validRouteName = name => typeof name === 'string' && NAME.test(name);

// When a 429 says the limit resets, read as the pi claude-account extension
// reads Anthropic's real responses: each window (5h, 7d) that is `rejected`
// resets at its own `-reset`; with none, a `rejected` overall status at
// `anthropic-ratelimit-unified-reset`. Each is epoch seconds, and only a
// time still ahead counts; the latest one wins. None means unknown.
const UNIFIED = 'anthropic-ratelimit-unified-';
export function resetOf(headers, now) {
  const at = name => { const ms = Number(headers.get(`${UNIFIED}${name}`)) * 1000; return ms > now() ? ms : null; };
  const windows = ['5h', '7d'].filter(window => headers.get(`${UNIFIED}${window}-status`) === 'rejected').map(window => at(`${window}-reset`));
  const resets = (windows.length ? windows : headers.get(`${UNIFIED}status`) === 'rejected' ? [at('reset')] : []).filter(Boolean);
  return resets.length ? Math.max(...resets) : null;
}

// The install's own grant as one of its routes, shaped as a borrowed one: its
// sign-in is made and refreshed by its custody alone, never from a route, and
// a token it cannot give is refused as its lend socket would refuse it (503
// subscription_unavailable), so the call moves to the next route.
const UNAVAILABLE = 'Subscription connection unavailable; reconnect required; no fallback';
function ownRoute({ custody, lender, log = line => console.error(line) }) {
  const refused = async () => ({ status: 409, data: { error: 'subscription_borrowed', lender } });
  return {
    borrowed: true,
    accessToken: () => custody.accessToken().catch(error => {
      log(`sidecar: Claude own route ${lender} token read failed: ${formatError(error)}`);
      throw Object.assign(Error(UNAVAILABLE), { refusal: 'subscription_unavailable' });
    }),
    async status() {
      const connected = (await custody.status().catch(error => {
        log(`sidecar: Claude own route ${lender} status check failed: ${formatError(error)}`);
        return null;
      }))?.connected === true;
      return { configured: true, connected, borrowed: true, lender, version: 0, expiresAt: null, reconnectRequired: false,
        failure: null, pending: null, credentialSource: 'borrowed', secretsExposed: false, fallback: false };
    },
    start: refused, finish: refused, disconnect: refused
  };
}

export function claudeRouter(list, { secret, own, now = Date.now, probeMs = PROBE_MS, log = line => console.error(line), logError = log }) {
  const ours = socketPath => Boolean(own && resolve(socketPath) === resolve(own.socketPath));
  const routes = list.map(({ name, socketPath }) => {
    const isOwn = ours(socketPath);
    return { name, kind: isOwn ? 'own' : 'borrowed',
      custody: isOwn ? ownRoute({ ...own, log }) : borrowedCustody({ socketPath, secret, now }) };
  });
  // Routes at their limit, by name: { until (null when unknown), probeAt, reason }.
  const limited = new Map();
  // Consecutive 401/403 refusals per route, reset on success, so a broken
  // sign-in cannot hide behind fallback indefinitely.
  const rejections = new Map();
  // Routes whose usage-limit cap has already been logged in this cap episode,
  // cleared when the limit resets (settle) or the route answers again.
  const capped = new Set();
  const time = at => new Date(at).toISOString();
  const settle = () => {
    for (const [name, hold] of limited) if (hold.until !== null && now() >= hold.until) {
      limited.delete(name);
      capped.delete(name);
      log(`sidecar: Claude route ${name}'s limit reset at ${time(hold.until)}; calls go to it again`);
    }
  };
  const usable = route => {
    const hold = limited.get(route.name);
    return !hold || (hold.until === null && now() >= hold.probeAt);
  };
  const chain = preferred => [...routes].sort((a, b) => (b.name === preferred) - (a.name === preferred));
  // With every route held, the one that may answer soonest: one with no known
  // reset before one waiting on its reset, then the one whose probe or reset is
  // due first, the chain's order between equals.
  const soonest = all => [...all].sort((a, b) => {
    const [x, y] = [limited.get(a.name), limited.get(b.name)];
    return (x.until !== null) - (y.until !== null) || x.probeAt - y.probeAt;
  })[0];
  // Where a call goes, and where it goes next each time it is refused.
  const order = preferred => {
    settle();
    const all = chain(preferred), ready = all.filter(usable);
    return ready.length ? ready : [soonest(all)];
  };
  const limit = (route, until, reason, holdMs = probeMs) => {
    limited.set(route.name, { until, probeAt: until ?? now() + holdMs, reason });
    log(`sidecar: Claude route ${route.name} refused (${reason})${until ? `, resets ${time(until)}` : ''}; calls go to the next route`);
  };
  const answered = route => {
    rejections.delete(route.name);
    capped.delete(route.name);
    if (limited.delete(route.name)) log(`sidecar: Claude route ${route.name} answers again; calls go to it again`);
  };

  // A route's token, as every call on it takes it: null when its lender is
  // unreachable or refuses to lend (the route is held LENDER_RETRY_MS, so calls
  // go to the next); '' when there is none, which fails as a missing
  // credential does (credential_missing), never on another route's.
  const tokenOf = route => route.custody.accessToken().catch(error => {
    if (error?.refusal !== 'subscription_unavailable') {
      log(`sidecar: Claude route ${route.name} token read failed: ${formatError(error)}`);
      return '';
    }
    limit(route, null, error.code ? `lender socket ${error.code}` : 'lender 503 subscription_unavailable', LENDER_RETRY_MS);
    return null;
  });

  // A call's fetch, noting a 429 it saw and when the account's limit resets:
  // only a 429 a call's own fetch saw marks a route, never "429" in an error's words.
  const watched = send => {
    const seen = { refused: false, until: null, rejected: null };
    seen.fetch = async (input, init) => {
      const response = await send(input, init);
      if (response.status === 429) Object.assign(seen, { refused: true, until: resetOf(response.headers, now) });
      // A lent token gone stale (the lender has issued a new one) or no longer allowed: refused for this call like an
      // unreachable lender.
      if (response.status === 401 || response.status === 403) seen.rejected = response.status;
      return response;
    };
    return seen;
  };
  // Holds a route its call saw refused, and drops a stale lent token so its next try borrows afresh.
  const refuse = (route, seen) => {
    if (seen.refused) {
      limit(route, seen.until, 'HTTP 429');
      if (!capped.has(route.name)) {
        capped.add(route.name);
        // Expected, not a fault: calls go to the next route until the limit resets. Logged with no category, so
        // never reported to Rails or GlitchTip (2538); repeated 401s and 403s below still are.
        logError(`sidecar: Claude ${route.kind} route ${route.name} capped (HTTP 429)${seen.until ? `, resets ${time(seen.until)}` : ''}; calls go to the next route`);
      }
      return;
    }
    route.custody.forget?.();
    limit(route, null, `HTTP ${seen.rejected}`, LENDER_RETRY_MS);
    const count = (rejections.get(route.name) ?? 0) + 1;
    rejections.set(route.name, count);
    if (count === REPEATED_REFUSAL_THRESHOLD) {
      logError(`sidecar: ERROR: Claude ${route.kind} route ${route.name} refused ${count} times in a row (HTTP ${seen.rejected}); sign-in may be broken`, { category: 'claude_route_refused' });
    }
  };

  // One try on one route. False when refused for its limit and another route
  // may take the call; otherwise the call's events, as they come. A last
  // route whose lender would not lend ends the call at the usage limit
  // (rate_limited), as a 429 there would: never sent with no key, which
  // pi-ai reads as no credential at all.
  async function attempt(route, models, method, model, context, opts, out, last) {
    const token = await tokenOf(route);
    if (token === null) {
      if (!last) return false;
      throw new UsageLimitError(route.name);
    }
    if (!token) throw new CredentialMissingError(route.name);
    // A 400 or 500 that mentions 429 is the route's own failure.
    const seen = watched(opts.fetch ?? globalThis.fetch);
    const source = models[method](model, context, { ...opts, apiKey: token, fetch: seen.fetch });
    let first = true;
    for await (const event of source) {
      if (first && event.type === 'error' && (seen.refused || seen.rejected)) {
        refuse(route, seen);
        if (!last) return false;
        if (seen.refused) throw new UsageLimitError(route.name);
        throw new TokenRejectedError(route.name, seen.rejected);
      }
      first = false;
      out.push(event);
    }
    const message = await source.result();
    if (message.stopReason !== 'error') answered(route);
    out.end(message);
    return true;
  }

  // Each route's state for the owner console, in the install's order.
  const view = () => {
    settle();
    const active = routes.find(route => !limited.has(route.name)) ?? routes[0];
    return routes.map(route => {
      const hold = limited.get(route.name);
      return { name: route.name, state: hold ? 'limited' : route === active ? 'active' : 'standby',
        fallback: route === active && route !== routes[0], resetAt: hold?.until ? time(hold.until) : null };
    });
  };
  const lead = routes[0].custody;

  return {
    names: routes.map(route => route.name),
    // A protected summary must never cross to another account if this one is unavailable.
    oneRouteToken: preferred => (preferred === undefined ? routes[0] : routes.find(route => route.name === preferred))?.custody.accessToken(),
    // As one borrowed custody: the default chain's token, for what asks for
    // the provider's credential without a conversation (web search), and the
    // status the owner console shows, with each route's.
    custody: { ...lead,
      accessToken: () => order()[0].custody.accessToken(),
      status: async () => ({ ...(await order()[0].custody.status()), routes: view() }) },
    // A call that is not a model's (web search) on the routes, as a model call
    // goes: the conversation's own route first, then each next one when its
    // lender is unreachable or its account answers 429. `run(token, fetch)`
    // makes the call on a route's token ('' when it has none) and fetch.
    // With no route's lender able to lend, it fails as lender_unreachable.
    async call(preferred, run, { fetch: send = globalThis.fetch } = {}) {
      const chosen = order(preferred);
      for (const [index, route] of chosen.entries()) {
        const last = index === chosen.length - 1;
        const token = await tokenOf(route);
        if (token === null) {
          if (last) throw Object.assign(new Error('credential lender unreachable'), { code: 'lender_unreachable' });
          continue;
        }
        const seen = watched(send);
        try {
          const result = await run(token, seen.fetch);
          answered(route);
          return result;
        } catch (error) {
          if (!seen.refused && !seen.rejected) throw error;
          refuse(route, seen);
          if (last) throw error;
        }
      }
    },
    // Models whose Claude calls go by route. `routeOf` names a call's
    // conversation's own route (its agent's), if any.
    wrap(models, routeOf) {
      const dispatch = method => (model, context, opts = {}) => {
        if (model.provider !== 'anthropic') return models[method](model, context, opts);
        const out = new AssistantMessageEventStream();
        void (async () => {
          const chosen = order(await routeOf(opts.sessionId).catch(error => {
          logError(`sidecar: ERROR: Claude route lookup failed for session ${opts.sessionId ?? 'unknown'}: ${formatError(error)}`);
          return undefined;
        }));
          for (const [index, route] of chosen.entries()) {
            if (await attempt(route, models, method, model, context, opts, out, index === chosen.length - 1)) break;
          }
        })().catch(error => {
          const errorMessage = error instanceof RouteRefusalError ? error.code : String(error?.message ?? error);
          const message = { role: 'assistant', content: [], api: model.api, provider: model.provider, model: model.id, usage: EMPTY_USAGE,
            stopReason: 'error', errorMessage, timestamp: Date.now() };
          out.push({ type: 'error', reason: 'error', error: message });
          out.end(message);
        });
        return out;
      };
      const overrides = { stream: dispatch('stream'), streamSimple: dispatch('streamSimple') };
      overrides.complete = async (...args) => overrides.stream(...args).result();
      overrides.completeSimple = async (...args) => overrides.streamSimple(...args).result();
      return new Proxy(models, { get(target, key) { const value = overrides[key] ?? target[key]; return typeof value === 'function' && !overrides[key] ? value.bind(target) : value; } });
    }
  };
}
