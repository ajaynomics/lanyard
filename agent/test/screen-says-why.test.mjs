// A screen script whose bridge failed said only `screen_failed`, and the visit
// only "(screen_failed)": nothing of why. The bridge's own last line, which
// says why it exited, goes with it, without any key or token it might hold.
import assert from 'node:assert/strict';
import test from 'node:test';
import { createServer } from 'node:http';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { screenScript } from '../computers.mjs';
import { retainedVisit } from '../browser.mjs';

const TOKEN = 'f'.repeat(64);

function setEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

// A platform that fails every lookup, its error code the token itself, as a
// careless one might echo it back.
async function failingPlatform(t, code = TOKEN) {
  const server = createServer((request, response) => response.writeHead(500, { 'content-type': 'application/json' }).end(JSON.stringify({ code })));
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); }));
  return `http://127.0.0.1:${server.address().port}`;
}

test('a screen script whose bridge failed says what the bridge said, with no token in it', async t => {
  setEnv(t, { SPRITES_URL: await failingPlatform(t), SPRITES_TOKEN: TOKEN, SPRITES_IMAGE: 'registry.example/acme/agent:test' });
  const ran = await screenScript('ss-why-1', ['node', '/opt/agent/visit.mjs', 'https://example.com/'], {}, ctx);
  assert.equal(ran.error.code, 'screen_failed');
  assert.match(ran.error.message, /^The screen's browser did not answer: sprites-bridge: looking up the sprite failed \(500 /);
  assert.doesNotMatch(ran.error.message, /f{32}/, 'the token is never in it');
});

test('a key in the bridge\'s line that is not the platform token is taken out too', async t => {
  const key = 'k3Y'.repeat(12);
  setEnv(t, { SPRITES_URL: await failingPlatform(t, key), SPRITES_TOKEN: TOKEN, SPRITES_IMAGE: 'registry.example/acme/agent:test' });
  const ran = await screenScript('ss-why-3', ['node', '/opt/agent/visit.mjs', 'https://example.com/'], {}, ctx);
  assert.equal(ran.error.message, 'The screen\'s browser did not answer: sprites-bridge: looking up the sprite failed (500 [redacted]).');
});

test('a long line from the bridge is cut to 300 characters', async t => {
  setEnv(t, { SPRITES_URL: await failingPlatform(t, 'too long '.repeat(60)), SPRITES_TOKEN: TOKEN, SPRITES_IMAGE: 'registry.example/acme/agent:test' });
  const ran = await screenScript('ss-why-4', ['node', '/opt/agent/visit.mjs', 'https://example.com/'], {}, ctx);
  const said = ran.error.message.replace(/^The screen's browser did not answer: /, '').replace(/\.$/, '');
  assert.equal(said.length, 301, 'cut to 300, and the ellipsis');
  assert.ok(said.endsWith('…'));
});

// A platform address with a password in it: fetch refuses it, naming the address, and the bridge crashes, its
// last line Node's version.
test('a bridge that failed on an address with a password in it says so without the password', async t => {
  setEnv(t, { SPRITES_URL: 'http://agent:hunter2@127.0.0.1:9', SPRITES_TOKEN: TOKEN, SPRITES_IMAGE: 'registry.example/acme/agent:test' });
  const ran = await screenScript('ss-why-2', ['node', '/opt/agent/visit.mjs', 'https://example.com/'], {}, ctx);
  assert.match(ran.error.message, /^The screen's browser did not answer: sprites-bridge: Request cannot be constructed from a URL that includes credentials: http:\/\/\[redacted\]@127\.0\.0\.1:9\//);
  assert.doesNotMatch(ran.error.message, /hunter2/);
});

test('a visit whose screen failed says why, not only screen_failed', async () => {
  const env = { onScreen: async () => ({ ok: false, error: { code: 'screen_failed', message: 'The screen\'s browser did not answer: sprites-bridge: the sprite did not start its relay in time' } }) };
  await assert.rejects(retainedVisit(async () => env).execute({ url: 'https://example.com/' }, {}, ctx),
    { message: 'The browser could not open https://example.com/ (screen_failed: The screen\'s browser did not answer: sprites-bridge: the sprite did not start its relay in time)' });
});
