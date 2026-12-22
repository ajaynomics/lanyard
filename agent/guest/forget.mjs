// Forgets the screen's browser, on an agent's Sprite: its sign-ins, cookies
// and everything else in its profile go, and it starts again on a new one
// (agent/guest/cdp.mjs, forget). Run as `browser` by the browser spawner, for
// the relay (agent/guest/spawner.mjs); it takes nothing but DevTools' address.
//
//   node forget.mjs
//
// Prints one JSON line: {ok: true}, or {ok: false, error}. Exits 3 when the
// screen's DevTools is not there, 1 when it did not forget.
const CDP = process.env.AGENT_CDP ?? 'http://127.0.0.1:9222';
const answer = (reply, code = 0) => { process.stdout.write(`${JSON.stringify(reply)}\n`); process.exit(code); };

let response;
try {
  response = await fetch(`${CDP}/forget`, { method: 'POST', signal: AbortSignal.timeout(30000) });
} catch (error) {
  answer({ ok: false, error: `The screen's browser is not there (${error?.name ?? 'Error'}).` }, 3);
}
if (response.ok) answer({ ok: true });
answer({ ok: false, error: `The screen's browser did not forget: ${response.status} ${(await response.text()).slice(0, 200)}` }, 1);
