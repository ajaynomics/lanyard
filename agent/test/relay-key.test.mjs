// A computer made under another platform token has another relay key, and
// its relay refuses this sidecar's on every hello. Its next start or make
// (sprites-bridge.mjs wake --guest-files) writes the current key into its
// environment file, which its guest reads at each start, and restarts it
// once; one whose relay takes the key is never written to or restarted. So
// does a computer whose image is kept, at any start, its guest files left as
// they are: a plain wake, or a desktop action that starts it beside an SSH one.
import assert from 'node:assert/strict';
import test from 'node:test';
import { createHmac, randomBytes } from 'node:crypto';
import { createServer } from 'node:http';
import { connect } from 'node:net';
import { wakeSprite, deskAction, tuneSpritesBridges } from '../computers.mjs';
import { guestBatches } from '../guest-files.mjs';
import { logOnFailure, spritesStandIn } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';

const ENVIRONMENT = '/etc/sprite/environment';
const VERSION = '/opt/agent/.guest-version';
const OLD_KEY = 'e'.repeat(64);

function spritesEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  Object.assign(process.env, values);
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

const environment = key => `export PORT='8080'\nexport SPRITE_RELAY_SECRET='${key}'\n`;
const listen = server => new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const close = server => new Promise(resolve => { server.close(resolve); server.closeAllConnections?.(); });
const since = (api, mark, pattern) => api.log.slice(mark).filter(line => pattern.test(line));

// Whether the relay starts the daemon for this key: its first line comes back.
function relayTakes({ ip, port }, key) {
  return new Promise(resolve => {
    const socket = connect({ host: ip, port }, () => socket.write(`AGENT-RELAY ${key} ${randomBytes(16).toString('hex')}\n`));
    socket.on('data', () => { socket.destroy(); resolve(true); });
    socket.on('error', () => {});
    socket.on('close', () => resolve(false));
  });
}

test('a computer whose relay refuses its key gets the current one at its start, restarts once, and never says it', async t => {
  const api = await spritesStandIn(await privateDir('omakase-relay-key-'), { guestFiles: true });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(() => api.close());
  const name = 'rk-b1-c1';
  const key = createHmac('sha256', api.token).update(`agent sprite relay ${name}`).digest('hex');
  // Made under another token: up to date but for its key.
  await wakeSprite(name);
  const sprite = api.sprites.get(name);
  sprite.files.set(VERSION, { content: Buffer.from((await guestBatches()).versionFile.content_b64, 'base64'), mode: 420, owner: 'root:root' });
  sprite.files.set(ENVIRONMENT, { content: Buffer.from(environment(OLD_KEY)), mode: 384, owner: 'root:root' });
  await api.stop(name);

  const said = [], mark = api.log.length;
  await wakeSprite(name, undefined, { guestFiles: true, onLog: line => said.push(line) });

  const file = sprite.files.get(ENVIRONMENT);
  assert.equal(file.content.toString('utf8'), environment(key), 'its port as before, and the current key');
  assert.equal(file.mode, 0o600);
  assert.equal(file.owner, 'root:root');
  assert.deepEqual(api.batches.filter(batch => batch.name === name).map(batch => batch.paths), [[ENVIRONMENT]], 'its environment file alone');
  assert.deepEqual(since(api, mark, /^POST .*\/(start|stop)$/), [`POST /v1/sprites/${name}/start`, `POST /v1/sprites/${name}/stop`, `POST /v1/sprites/${name}/start`]);
  assert.equal(await relayTakes(sprite, key), true, 'its relay takes the current key');
  assert.equal(await relayTakes(sprite, OLD_KEY), false, 'and no longer the old one');
  assert.deepEqual(said, []);

  // Its key is right now: its next start writes nothing and restarts nothing.
  await api.stop(name);
  const again = api.log.length;
  await wakeSprite(name, undefined, { guestFiles: true });
  assert.equal(api.batches.filter(batch => batch.name === name).length, 1, 'nothing more written');
  assert.deepEqual(since(api, again, /^POST .*\/(start|stop)$/), [`POST /v1/sprites/${name}/start`]);
});

// A kept computer made under another token: an older server.js and version,
// which a kept image keeps, and the old key; stopped.
async function keptSprite(api, name, onLog) {
  await wakeSprite(name, undefined, { onLog });
  const { files } = api.sprites.get(name);
  files.set('/opt/agent/server.js', { content: Buffer.from('// an older desktop server\n'), mode: 420, owner: 'root:root' });
  files.set(VERSION, { content: Buffer.from('an older version\n'), mode: 420, owner: 'root:root' });
  files.set(ENVIRONMENT, { content: Buffer.from(environment(OLD_KEY)), mode: 384, owner: 'root:root' });
  await api.stop(name);
}

function assertRekeyedOnly(api, name, mark) {
  const { files } = api.sprites.get(name);
  const key = createHmac('sha256', api.token).update(`agent sprite relay ${name}`).digest('hex');
  assert.equal(files.get(ENVIRONMENT).content.toString('utf8'), environment(key), 'the current key');
  assert.equal(files.get(ENVIRONMENT).mode, 0o600);
  assert.equal(files.get('/opt/agent/server.js').content.toString('utf8'), '// an older desktop server\n', 'its guest files as its image made them');
  assert.equal(files.get(VERSION).content.toString('utf8'), 'an older version\n');
  assert.deepEqual(api.batches.filter(batch => batch.name === name).map(batch => batch.paths), [[ENVIRONMENT]], 'its environment file alone');
  assert.deepEqual(since(api, mark, /^POST .*\/(start|stop)$/), [`POST /v1/sprites/${name}/start`, `POST /v1/sprites/${name}/stop`, `POST /v1/sprites/${name}/start`]);
  return key;
}

test('a kept computer whose relay refuses its key gets the current one at a plain wake, its guest files left alone', async t => {
  const api = await spritesStandIn(await privateDir('omakase-relay-key-kept-'), { guestFiles: true });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(() => api.close());
  const name = 'rk-b1-c2';
  const said = logOnFailure(t);
  await keptSprite(api, name, said);
  const mark = api.log.length;
  await wakeSprite(name, undefined, { onLog: said });
  const key = assertRekeyedOnly(api, name, mark);
  assert.equal(await relayTakes(api.sprites.get(name), key), true, 'its relay takes the current key');
});

test('a kept computer beside an SSH one gets the current key when a desktop action starts it, then acts', async t => {
  const devtools = createServer((request, response) => response.writeHead(404).end('Not found'));
  await listen(devtools);
  t.after(() => close(devtools));
  const desk = createServer((request, response) => response.end(JSON.stringify({ ok: true, result: 'captured', width: 1280, height: 800, image_b64: 'iVBORw==' })));
  await listen(desk);
  t.after(() => close(desk));
  const api = await spritesStandIn(await privateDir('omakase-relay-key-desk-'), { guestFiles: true,
    guestEnv: { PI_DESKTOP_TOKEN: 'd'.repeat(64) }, relayArgs: ['--desk-port', String(desk.address().port)] });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(tuneSpritesBridges({ cdpPort: String(devtools.address().port), screenWaitMs: '15000' }));
  t.after(() => api.close());
  const name = 'rk-b1-c3';
  await keptSprite(api, name);
  const mark = api.log.length;
  // As a retained desktop whose image is kept: no wake first, the bridge starts it.
  const answer = await deskAction(name, { action: 'screenshot' }, { existing: true });
  assert.match(answer, /"result":"captured"/);
  assertRekeyedOnly(api, name, mark);
});

// A relay its key cannot be checked on is said, never taken for one that took
// the key: the wake fails, naming why, and nothing is written (#764).
async function unreachableWake(t, name, front, env = {}) {
  const api = await spritesStandIn(await privateDir('omakase-relay-key-unreachable-'), { guestFiles: true, front: asked => asked === name ? front : 'relays' });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image, ...env });
  t.after(() => api.close());
  await keptSprite(api, name);
  await assert.rejects(wakeSprite(name), { message: new RegExp(`^sprites-bridge: RelayUnreachable: ${name}'s relay `) });
  assert.equal(api.sprites.get(name).files.get(ENVIRONMENT).content.toString('utf8'), environment(OLD_KEY), 'nothing written');
  assert.deepEqual(api.batches.filter(batch => batch.name === name), []);
}

test('a kept computer whose relay drops every connection fails its wake in seconds, its key unwritten', { timeout: 30000 }, async t =>
  unreachableWake(t, 'rk-d1-c1', 'drops'));

test('a kept computer whose relay refuses every connection fails its wake once the relay has had 30 s to bind', { timeout: 60000 }, async t =>
  unreachableWake(t, 'rk-d1-c2', 'refuses'));

test('a kept computer reached through the platform, whose connect never answers, fails its wake in seconds', { timeout: 30000 }, async t =>
  unreachableWake(t, 'rk-d1-c3', 'holds', { SPRITES_RELAY: 'connect' }));

// One that takes the connection and never answers took the key, as a refusal
// is a hang-up at once: the wake goes on, writes nothing, and says so.
test('a kept computer whose relay holds the key check open is woken as it is, and the wake says so', { timeout: 30000 }, async t => {
  const name = 'rk-d1-c4';
  const api = await spritesStandIn(await privateDir('omakase-relay-key-held-'), { guestFiles: true, front: asked => asked === name ? 'holds' : 'relays' });
  spritesEnv(t, { SPRITES_URL: api.url, SPRITES_TOKEN: api.token, SPRITES_IMAGE: api.image });
  t.after(() => api.close());
  await keptSprite(api, name);
  const said = [];
  await wakeSprite(name, undefined, { onLog: line => said.push(line) });
  assert.equal(api.sprites.get(name).files.get(ENVIRONMENT).content.toString('utf8'), environment(OLD_KEY));
  assert.deepEqual(api.batches.filter(batch => batch.name === name), []);
  assert.deepEqual(said, [`sprites-bridge: ${name}'s relay took its key but sent nothing in 15 s\n`]);
});
