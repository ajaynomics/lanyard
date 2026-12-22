// A Sprite computer may name its own Sprites service (Rails' Computer#sprite_service):
// its Sprites are then on SPRITES_<NAME>_URL with SPRITES_<NAME>_TOKEN, which deploy
// supplies as it does SPRITES_URL and SPRITES_TOKEN; unnamed, on those, as before.
// Against two test/sprites-stand-in.mjs platforms, each taking only its own token.
import assert from 'node:assert/strict';
import test from 'node:test';
import { writeFile } from 'node:fs/promises';
import { join, dirname } from 'node:path';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';
import { BACKGROUND_CONTEXT as ctx } from '@earendil-works/chord/context';
import { validComputer, spritesComputers, wakeSprite } from '../computers.mjs';
import { createServer } from '../server.mjs';
import { connect } from 'node:net';
import { spritesStandIn, logOnFailure } from './sprites-stand-in.mjs';
import { privateDir } from './processes.mjs';
import { waitFor, BOUND_MS } from './wait-for.mjs';
import { railsStandIn, definition } from './rails-stand-in.mjs';
import { scriptedProvider, fauxAssistantMessage as message, fauxToolCall as call } from './scripted-provider.mjs';

const BRIDGE = join(dirname(fileURLToPath(import.meta.url)), '..', 'sprites-bridge.mjs');
const OTHER_TOKEN = 'synthetic-example-service-token';
const scope = { actorId: 'alice', workspaceId: 'one' };
const SIDECAR = 'sidecar-token-0123456789';

function setEnv(t, values) {
  const saved = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
  for (const [key, value] of Object.entries(values)) if (value === undefined) delete process.env[key]; else process.env[key] = value;
  t.after(() => { for (const [key, value] of Object.entries(saved)) if (value === undefined) delete process.env[key]; else process.env[key] = value; });
}

// The install's platform and a second, "example", each with its own token.
async function twoPlatforms(t) {
  const home = await spritesStandIn(await privateDir('omakase-service-home-'));
  const other = await spritesStandIn(await privateDir('omakase-service-other-'), { token: OTHER_TOKEN });
  t.after(async () => { await home.close(); await other.close(); });
  setEnv(t, { SPRITES_URL: home.url, SPRITES_TOKEN: home.token, SPRITES_IMAGE: home.image,
    SPRITES_EXAMPLE_URL: other.url, SPRITES_EXAMPLE_TOKEN: OTHER_TOKEN });
  return { home, other };
}

test('a Sprite computer may name its service; nothing else may, and only by a plain name', () => {
  assert.deepEqual(validComputer({ provider: 'sprites', name: 'ss-bot-1', service: 'example' }), { provider: 'sprites', name: 'ss-bot-1', service: 'example' });
  assert.deepEqual(validComputer({ provider: 'sprites', name: 'ss-bot-1', size: { cpus: 2, memoryMib: 2048, diskMib: 8192 }, service: 'example' }),
    { provider: 'sprites', name: 'ss-bot-1', size: { cpus: 2, memoryMib: 2048, diskMib: 8192 }, service: 'example' });
  for (const bad of [{ provider: 'boxd', name: 'ss-bot-1', service: 'example' }, { provider: 'local', service: 'example' },
    ...['', 'Example', '1st', 'ex-ample', 'ex_ample', 'a'.repeat(33), null, 7].map(service => ({ provider: 'sprites', name: 'ss-bot-1', service }))])
    assert.equal(validComputer(bad), undefined, JSON.stringify(bad));
});

test('a named service\'s Sprite is made and reached on its platform with its token; an unnamed one stays on the install\'s', async t => {
  const { home, other } = await twoPlatforms(t);
  const computers = spritesComputers({ idleMs: 400, token: home.token, image: home.image, onLog: logOnFailure(t) });
  t.after(() => computers.close());

  const named = await computers.serving('example').env('ss-b3-c1');
  let output = '';
  assert.equal((await named.exec('pwd', { onOutput: text => { output += text; } }, ctx)).ok, true);
  assert.equal(output.trim(), other.homeOf('ss-b3-c1'), 'its shell runs on the named service\'s Sprite');
  assert.ok(!home.sprites.has('ss-b3-c1'), 'never made on the install\'s service');

  await computers.env('ss-b4-c1');
  assert.ok(home.sprites.has('ss-b4-c1') && !other.sprites.has('ss-b4-c1'), 'unnamed: the install\'s service, as before');
});

// Moving a computer changes only its service: the same Sprite name, now looked up on the other.
test('the same Sprite name, moved to a named service, is looked up there and not on the install\'s', async t => {
  const { home, other } = await twoPlatforms(t);
  const computers = spritesComputers({ idleMs: 400, token: home.token, image: home.image, onLog: logOnFailure(t) });
  t.after(() => computers.close());
  await wakeSprite('ss-b5-c1');
  assert.equal((await computers.state('ss-b5-c1')).state, 'running');
  assert.equal((await computers.serving('example').state('ss-b5-c1')).state, 'missing');
  assert.ok(other.log.includes('GET /v1/sprites/ss-b5-c1'), other.log.join('\n'));
  assert.equal((await computers.state('ss-b5-c1')).state, 'running', 'unnamed again: back on the install\'s');
});

test('a service with no URL or no token fails loudly, and never falls back to the install\'s', async t => {
  const { home } = await twoPlatforms(t);
  const computers = spritesComputers({ idleMs: 400, token: home.token, image: home.image, onLog: logOnFailure(t) });
  t.after(() => computers.close());
  assert.throws(() => computers.serving('missing'), /sprite_service_unconfigured: missing/);
  setEnv(t, { SPRITES_HALF_URL: 'https://sprites.example.test' });
  assert.throws(() => computers.serving('half'), /sprite_service_unconfigured: half/);
  assert.throws(() => computers.serving('Bad-Name'), /sprite_service_invalid/);

  const ran = await promisify(execFile)(process.execPath, [BRIDGE, 'ss-b6-c1', '--service', 'missing', 'state']).catch(error => error);
  assert.equal(ran.code, 1);
  assert.match(ran.stderr, /SPRITES_MISSING_TOKEN is not set/);
  const bad = await promisify(execFile)(process.execPath, [BRIDGE, 'ss-b6-c1', '--service', 'Bad', 'state']).catch(error => error);
  assert.equal(bad.code, 1);
  assert.match(bad.stderr, /--service needs a plain lower-case name/);
  assert.deepEqual(home.log.filter(line => line.includes('ss-b6')), [], 'the install\'s service is never asked');
});

test('a named service\'s token is in no log line and no error, whatever its platform or bridge says', async t => {
  const { home } = await twoPlatforms(t);
  setEnv(t, { SPRITES_EXAMPLE_TOKEN: 'svc-refused-token-1' });
  const logs = [];
  const computers = spritesComputers({ idleMs: 400, token: home.token, image: home.image, onLog: text => logs.push(text) });
  t.after(() => computers.close());
  const refused = await computers.serving('example').state('ss-b7-c1').catch(error => error);
  assert.ok(refused instanceof Error, 'the platform refused the token');

  // A bridge that repeats what its platform said, token and all.
  const dir = await privateDir('omakase-service-bridge-');
  const bridge = join(dir, 'sprites-bridge.mjs');
  await writeFile(bridge, "process.stderr.write(`sprites-bridge: the platform said Bearer ${process.env.SPRITES_EXAMPLE_TOKEN}\\n`); process.exit(1);\n");
  const echoing = spritesComputers({ idleMs: 400, token: home.token, image: home.image, bridge, onLog: text => logs.push(text) });
  t.after(() => echoing.close());
  const answered = await echoing.serving('example').retained('ss-b7-c2').onScreen(['visit.mjs'], {}, ctx).catch(error => error);
  const said = [...logs, refused.message, JSON.stringify(answered), String(answered?.message ?? '')].join('\n');
  assert.match(said, /the platform said Bearer \[redacted\]/, said);
  assert.doesNotMatch(said, /svc-refused-token/);
});

// Rails sends the service in the definition, and with each call about a conversation's computer.
test('a definition\'s named service is reached, and Rails\' state, screen, connector, file, rebase and removal calls go there too', async t => {
  const { home, other } = await twoPlatforms(t);
  const cwd = await privateDir('omakase-service-server-');
  const app = await createServer({ storePath: join(cwd, 'state.sqlite'), sidecarToken: SIDECAR, railsToken: 'rails-token-0123456789',
    sprites: { token: home.token, image: home.image, idleMs: 400 } }, {
    ...scriptedProvider([message(call('bash', { command: 'pwd' }), { stopReason: 'toolUse' }), message('done')]),
    authorize: async s => ({ actorId: s.actorId, workspaceId: s.workspaceId, allowed: true, cwd }), invoke: railsStandIn().invoke,
    onComputerLog: logOnFailure(t), computerRetryMs: [] });
  const { port } = await app.listen(0);
  t.after(() => app.close());
  const { id } = await app.runtime.create({ ...scope, requestId: 'create' });
  const sub = await app.runtime.submit(id, { ...scope, requestId: 'shell', content: 'where?',
    definition: definition({ computer: { provider: 'sprites', name: 'ss-b8', service: 'example' } }) });
  assert.equal((await (await app.runtime.harness.submission(sub.id, ctx)).wait(ctx)).status, 'done');
  assert.ok(other.sprites.has(`ss-b8-c${id}`) && !home.sprites.has(`ss-b8-c${id}`), 'made on the named service');

  const computer = (method, query) => fetch(`http://127.0.0.1:${port}/v1/conversations/${id}/computer?actorId=alice&workspaceId=one&computer=ss-b8${query}`,
    { method, headers: { authorization: `Bearer ${SIDECAR}` } }).then(async response => ({ status: response.status, body: await response.json() }));
  assert.equal((await computer('GET', '&service=example')).body.state, 'running');
  assert.equal((await computer('GET', '')).body.state, 'missing', 'unnamed: the install\'s, where it is not');
  assert.notEqual((await computer('GET', '&service=missing')).status, 200, 'an unconfigured service fails');

  // The screen wakes its Sprite on the named service: ss-b9's is made there, never on the install's.
  const socket = connect(port, '127.0.0.1');
  t.after(() => socket.destroy());
  socket.write(`GET /v1/conversations/${id}/screen?actorId=alice&workspaceId=one&computer=ss-b9&service=example HTTP/1.1\r\nHost: sidecar.example.test\r\n` +
    `Authorization: Bearer ${SIDECAR}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n`);
  await waitFor(() => other.sprites.has(`ss-b9-c${id}`), BOUND_MS, 'the screen\'s Sprite made on the named service');
  assert.ok(!home.sprites.has(`ss-b9-c${id}`));

  // A command connector's process, and files saved to the computer, are on its service too.
  const named = prefix => ({ ...scope, computer: { provider: 'sprites', name: prefix, service: 'example' } });
  await app.runtime.connector(id, 'fixture', { ...named('ss-c1'), entry: { command: process.execPath, args: ['-e', 'process.exit(0)'], env: {}, cwd: null },
    message: { jsonrpc: '2.0', id: 'r1', method: 'tools/list', params: {} } }).catch(() => {});
  await app.runtime.saveFiles(id, { ...named('ss-c2'), taskId: 'email', callId: 'mail-1', files: [{ name: 'a.txt', type: 'text/plain', size: 1, held: 0 }] }).catch(() => {});
  for (const prefix of ['ss-c1', 'ss-c2'])
    assert.ok(other.sprites.has(`${prefix}-c${id}`) && !home.sprites.has(`${prefix}-c${id}`), `${prefix}: made on the named service`);

  const rebase = more => fetch(`http://127.0.0.1:${port}/v1/conversations/${id}/computer/rebase`, { method: 'POST',
    headers: { authorization: `Bearer ${SIDECAR}`, 'content-type': 'application/json' }, body: JSON.stringify({ ...scope, computer: 'ss-b8', image: home.image, ...more }) });
  assert.equal((await rebase({})).status, 404, 'unnamed: not on the install\'s');
  assert.equal((await rebase({ service: 'example' })).status, 200, 'rebased on the named service');
  assert.deepEqual((await computer('DELETE', '&service=example')).body, { removed: true });
  assert.ok(!other.sprites.has(`ss-b8-c${id}`), 'removed from the named service');
});
