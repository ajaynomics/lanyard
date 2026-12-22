import assert from 'node:assert/strict';
import test from 'node:test';
import { writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { WebSocketServer } from 'ws';
import * as realBrowser from './real-browser.mjs';
import { devToolsAddress, evaluatePage, navigatePage } from './real-browser.mjs';
import { privateDir, spawnGroup } from './processes.mjs';

function fakeBrowser(t, code) {
  const child = spawnGroup(t, process.execPath, ['-e', code], { stdio: ['ignore', 'ignore', 'pipe'] });
  let said = '';
  child.stderr.on('data', chunk => { said = (said + chunk).slice(-4000); });
  return { child, stderr: () => said };
}

// A browser that never says its port fails the test that started it at once,
// by name, not as a fetch to port "false" ten seconds later.
test('a browser that never writes its debug port fails, saying so', async () => {
  const profile = await privateDir('omakase-no-port-');
  await assert.rejects(devToolsAddress(profile, { tries: 2 }), /browser debug port did not come up/);
});

test('a port file Chromium has made but not yet written fails the same way', async () => {
  const profile = await privateDir('omakase-empty-port-');
  await writeFile(join(profile, 'DevToolsActivePort'), '');
  await assert.rejects(devToolsAddress(profile, { tries: 2 }), /browser debug port did not come up/);
});

test('a written port is the address', async () => {
  const profile = await privateDir('omakase-port-');
  await writeFile(join(profile, 'DevToolsActivePort'), '45123\n/devtools/browser/x\n');
  assert.equal(await devToolsAddress(profile, { tries: 2 }), 'http://127.0.0.1:45123');
});

async function fakeCdpTab(t, onMessage) {
  const wss = new WebSocketServer({ host: '127.0.0.1', port: 0 });
  await new Promise(resolve => wss.once('listening', resolve));
  t.after(() => new Promise(resolve => { for (const client of wss.clients) client.terminate(); wss.close(resolve); }));
  wss.on('connection', socket => {
    socket.on('message', raw => onMessage(socket, JSON.parse(String(raw))));
  });
  return { webSocketDebuggerUrl: `ws://127.0.0.1:${wss.address().port}` };
}

test('navigatePage enables Page events and waits for Page.loadEventFired instead of returning on Page.navigate alone', async t => {
  const methods = [];
  let releaseLoad;
  const navigated = Promise.withResolvers();
  const tab = await fakeCdpTab(t, (socket, message) => {
    methods.push(message.method);
    if (message.method === 'Page.enable') return void socket.send(JSON.stringify({ id: message.id, result: {} }));
    if (message.method === 'Page.navigate') {
      socket.send(JSON.stringify({ id: message.id, result: { frameId: 'f1', loaderId: 'l1' } }));
      releaseLoad = () => socket.send(JSON.stringify({ method: 'Page.loadEventFired', params: { timestamp: 1 } }));
      navigated.resolve();
    }
  });

  let settled = false;
  const going = navigatePage(tab, 'https://person.example.com:4567/upload').then(result => { settled = true; return result; });
  await navigated.promise;
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(settled, false, 'must wait for Page.loadEventFired after Page.navigate answers');
  releaseLoad();
  const reply = await going;
  assert.equal(reply.frameId, 'f1');
  assert.deepEqual(methods, ['Page.enable', 'Page.navigate']);
});

test('navigatePage fails loudly on navigation errorText or early socket close', async t => {
  const failed = await fakeCdpTab(t, (socket, message) => {
    if (message.method === 'Page.enable') return void socket.send(JSON.stringify({ id: message.id, result: {} }));
    if (message.method === 'Page.navigate') {
      socket.send(JSON.stringify({ id: message.id, result: { frameId: 'f1', errorText: 'net::ERR_CONNECTION_CLOSED' } }));
    }
  });
  await assert.rejects(navigatePage(failed, 'https://person.example.com:4567/upload'),
    error => /net::ERR_CONNECTION_CLOSED/.test(error.message) && error.errorText === 'net::ERR_CONNECTION_CLOSED');

  const dropped = await fakeCdpTab(t, (socket, message) => {
    if (message.method === 'Page.enable') return void socket.send(JSON.stringify({ id: message.id, result: {} }));
    if (message.method === 'Page.navigate') {
      socket.send(JSON.stringify({ id: message.id, result: { frameId: 'f1', loaderId: 'l1' } }));
      socket.close();
    }
  });
  await assert.rejects(navigatePage(dropped, 'https://person.example.com:4567/upload'), /closed before .* finished loading/);

  const silent = await fakeCdpTab(t, (socket, message) => {
    if (message.method === 'Page.enable') return void socket.send(JSON.stringify({ id: message.id, result: {} }));
    if (message.method === 'Page.navigate') socket.send(JSON.stringify({ id: message.id, result: { frameId: 'f1', loaderId: 'l1' } }));
  });
  await assert.rejects(navigatePage(silent, 'https://person.example.com:4567/upload', { timeoutMs: 50 }), /did not finish loading within 50 ms/);
});

// A loaded CI host took over 15 s for a fresh browser's first page (15 Dec: same-tab.test.mjs:41 and :143). The one bound waits past that and still fails a
// page that never loads, naming it and the wait. Mock timers stand in for the clock.
test('navigatePage waits past a slow first load, and fails a page that never loads at its one bound, by URL', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const tabLoading = () => {
    const navigated = Promise.withResolvers();
    return { navigated, tab: fakeCdpTab(t, (socket, message) => {
      if (message.method === 'Page.enable') return void socket.send(JSON.stringify({ id: message.id, result: {} }));
      if (message.method === 'Page.navigate') {
        socket.send(JSON.stringify({ id: message.id, result: { frameId: 'f1', loaderId: 'l1' } }));
        navigated.resolve(() => socket.send(JSON.stringify({ method: 'Page.loadEventFired', params: { timestamp: 1 } })));
      }
    }) };
  };

  const slow = tabLoading();
  const going = navigatePage(await slow.tab, 'https://person.example.com:4567/slow');
  const load = await slow.navigated.promise;
  t.mock.timers.tick(20000);
  load();
  assert.equal((await going).frameId, 'f1', 'a first load slower than 15 s still loads');

  const hung = tabLoading();
  let settled = false;
  const waiting = navigatePage(await hung.tab, 'https://person.example.com:4567/hung').finally(() => { settled = true; });
  waiting.catch(() => {});
  await hung.navigated.promise;
  t.mock.timers.tick(20000);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(settled, false, 'a page still loading at 20 s is still waited on');
  t.mock.timers.tick(280000);
  await assert.rejects(waiting, /https:\/\/person\.example\.com:4567\/hung did not finish loading within \d+ ms/, 'and fails, by URL, inside the suite\'s 300 s');
});

test('evaluatePage returns values and rejects on CDP errors or closed sockets instead of returning undefined', async t => {
  const ok = await fakeCdpTab(t, (socket, message) => {
    socket.send(JSON.stringify({ id: message.id, result: { result: { type: 'string', value: 'visible' } } }));
  });
  assert.equal(await evaluatePage(ok, 'document.visibilityState'), 'visible');

  const destroyed = await fakeCdpTab(t, (socket, message) => {
    socket.send(JSON.stringify({ id: message.id, error: { code: -32000, message: 'Execution context was destroyed.' } }));
  });
  await assert.rejects(evaluatePage(destroyed, 'document.visibilityState'), /Execution context was destroyed/);

  const closed = await fakeCdpTab(t, socket => socket.close());
  await assert.rejects(evaluatePage(closed, 'document.visibilityState'), /closed/);
});

test('a browser that exits without writing DevToolsActivePort fails at once, naming its exit code and stderr', async t => {
  const profile = await privateDir('omakase-exited-port-');
  const { child, stderr } = fakeBrowser(t, 'process.stderr.write("shm exhausted\\n", () => process.exit(2));');
  let ticks = 0;
  await assert.rejects(
    devToolsAddress(profile, {
      child, stderr,
      sleep: async () => { ticks++; await new Promise(resolve => setTimeout(resolve, 10)); }
    }),
    /browser debug port did not come up:.*exited.*code 2.*shm exhausted/s
  );
  assert.ok(ticks < 50, `expected prompt exit failure, polled ${ticks} times`);
});

test('a browser killed by a signal without writing DevToolsActivePort fails at once, naming its signal and stderr', async t => {
  const profile = await privateDir('omakase-signalled-port-');
  const { child, stderr } = fakeBrowser(t, 'process.stderr.write("bus error\\n", () => process.kill(process.pid, "SIGKILL"));');
  let ticks = 0;
  await assert.rejects(
    devToolsAddress(profile, {
      child, stderr,
      sleep: async () => { ticks++; await new Promise(resolve => setTimeout(resolve, 10)); }
    }),
    /browser debug port did not come up:.*signal SIGKILL.*bus error/s
  );
  assert.ok(ticks < 50, `expected prompt signal failure, polled ${ticks} times`);
});

test('a browser that stays alive and never writes DevToolsActivePort fails after the same 10 s bound with its stderr', async t => {
  const profile = await privateDir('omakase-hung-port-');
  const { child, stderr } = fakeBrowser(t, 'process.stderr.write("waiting on display\\n"); setInterval(() => {}, 1 << 30);');
  await new Promise(resolve => child.stderr.once('data', resolve));
  let ticks = 0;
  await assert.rejects(
    devToolsAddress(profile, {
      child, stderr,
      sleep: async () => { ticks++; }
    }),
    /browser debug port did not come up:.*after 10000 ms.*waiting on display/s
  );
  assert.equal(ticks, 200, 'same 200-tick bound, never a longer loop');
});

test('an aborted signal stops waiting for DevToolsActivePort at once, keeping stderr', async t => {
  const profile = await privateDir('omakase-aborted-port-');
  const { child, stderr } = fakeBrowser(t, 'process.stderr.write("still starting\\n"); setInterval(() => {}, 1 << 30);');
  await new Promise(resolve => child.stderr.once('data', resolve));
  const controller = new AbortController();
  let ticks = 0;
  await assert.rejects(
    devToolsAddress(profile, {
      child, signal: controller.signal, stderr,
      sleep: async () => { ticks++; if (ticks === 3) controller.abort(); }
    }),
    /browser debug port did not come up:.*still starting/s
  );
  assert.equal(ticks, 3);
});

test('a browser that writes DevToolsActivePort while running yields its address on an injected clock', async t => {
  const profile = await privateDir('omakase-late-port-');
  const { child, stderr } = fakeBrowser(t, 'setInterval(() => {}, 1 << 30);');
  let ticks = 0;
  const address = await devToolsAddress(profile, {
    child, stderr,
    sleep: async () => {
      ticks++;
      if (ticks === 5) await writeFile(join(profile, 'DevToolsActivePort'), '45124\n/devtools/browser/ok\n');
    }
  });
  assert.equal(address, 'http://127.0.0.1:45124');
  assert.equal(ticks, 5);
});

test('real-browser Chromium flags disable /dev/shm usage like the other drivers', () => {
  assert.equal(typeof realBrowser.chromiumFlags, 'function');
  const flags = realBrowser.chromiumFlags('/tmp/profile', ['--ignore-certificate-errors']);
  assert.ok(flags.includes('--disable-dev-shm-usage'), `missing --disable-dev-shm-usage in ${flags.join(' ')}`);
  assert.ok(flags.includes('--user-data-dir=/tmp/profile'));
});
