import { fork, spawn } from 'node:child_process';
import { once } from 'node:events';
import { writeFile, mkdtemp } from 'node:fs/promises';
import { rmSync, mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { waitFor } from './wait-for.mjs';

// A browser, and anything a guest script starts, leads its own process group,
// so stopping it kills every renderer and helper it forked: killing Chromium's
// first process alone can leave the rest running, and a test file holding a
// child's pipes never exits. The test's teardown stops it whether the test
// passed, failed or threw; the process's exit stops any a teardown missed.
const groups = new Set();
export const stopGroup = child => {
  groups.delete(child.pid);
  try {
    process.kill(-child.pid, 'SIGKILL');
  } catch (error) {
    if (error.code !== 'ESRCH') throw error;
  }
};
process.on('exit', () => { for (const pid of groups) stopGroup({ pid }); });
export function spawnGroup(t, program, args, options = {}) {
  const child = spawn(program, args, { ...options, detached: true });
  if (child.pid) {
    groups.add(child.pid);
    t.after(() => stopGroup(child));
  }
  return child;
}

// Every test process gets its own private parent directory (mode 0700) and
// creates its temporary directories inside it, so no path is shared with
// another test run or agent using the host temp directory. The parent is
// removed when this process exits, after cases closed their runtimes and
// stopped their processes.
let parent;
// After the groups above are stopped; a browser may still be writing as it dies.
process.on('exit', () => { if (parent) rmSync(parent, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }); });
export async function privateDir(prefix) {
  parent ??= mkdtempSync(join(tmpdir(), 'omakase-agent-test-'));
  return mkdtemp(join(parent, prefix));
}

// Every sidecar process this module started, so callers can prove cleanup and
// never signal a process they did not start.
const started = new Map();
export const startedProcesses = () => [...started.values()].map(({ pid, exited }) => ({ pid, exited: exited() }));

// options.env: extra environment for this process only (synthetic sentinels in
// tests); the base is PATH/HOME/LANG, never the caller's environment.
export async function launch(config, directory, suffix = '', options = {}) {
  const file = join(directory, `process${suffix}.json`);
  await writeFile(file, JSON.stringify(config), { mode: 0o600 });
  const child = fork(new URL('./process-entry.mjs', import.meta.url), [file], {
    execArgv: ['--import', new URL('./local-only.mjs', import.meta.url).pathname],
    env: { PATH: '/usr/bin:/bin', HOME: directory, LANG: 'C.UTF-8', ...options.env },
    stdio: ['ignore', 'pipe', 'pipe', 'ipc'] });
  const exited = () => child.exitCode !== null || child.signalCode !== null;
  started.set(child.pid, { pid: child.pid, exited });
  let logs = '';
  child.stdout.on('data', chunk => { logs += chunk; });
  child.stderr.on('data', chunk => { logs += chunk; });
  const ready = await Promise.race([once(child, 'message').then(([message]) => message),
    once(child, 'exit').then(([code]) => { throw new Error(`fixture_exit_${code}: ${logs}`); })]);
  return { child, pid: child.pid, ...ready, logs: () => logs,
    url: `http://127.0.0.1:${ready.port}`,
    inspect(id) { return this.ipc({ type: 'inspect', id }); },
    /** Scripted-model calls and refused non-local attempts, even when not ready. */
    stats() { return this.ipc({ type: 'stats' }); },
    async ipc(request) {
      const nonce = randomUUID();
      const reply = new Promise((resolve, reject) => {
        const listener = message => {
          if (message?.type !== 'inspection' || message.nonce !== nonce) return;
          child.off('message', listener);
          message.error ? reject(new Error(message.error)) : resolve(message.value);
        };
        child.on('message', listener);
      });
      child.send({ ...request, nonce });
      return reply;
    },
    async stop(signal = 'SIGTERM') {
      if (exited()) return;
      const done = once(child, 'exit');
      child.kill(signal);
      await done;
    }
  };
}
export function client(process, config, scope = { actorId: 'alice', workspaceId: 'one' }) {
  return async (path, data, method) => {
    const request = await fetch(process.url + path, { method: method ?? (data ? 'POST' : 'GET'),
      headers: { authorization: `Bearer ${config.sidecarToken}`, 'content-type': 'application/json' },
      ...(data ? { body: JSON.stringify({ ...scope, ...data }) } : {}) });
    return { status: request.status, body: await request.json() };
  };
}
// Every entry, paged as Rails' Conversation#sync! pages them: `read(after)`
// answers one page, from a runtime's entries() or GET .../entries.
export async function history(read) {
  const entries = [];
  let after;
  for (;;) {
    const page = await read(after);
    entries.push(...page.entries);
    if (!page.more) return entries;
    after = page.cursor;
  }
}

/**
 * Waits for cdp.mjs to print its bound loopback port on stdout and returns it.
 * Fails loudly if the child exits or errors before binding.
 */
export function listenCdpPort(child) {
  return new Promise((resolve, reject) => {
    let stdout = '', stderr = '';
    const cleanup = () => {
      child.stdout?.off('data', onOut);
      child.stderr?.off('data', onErr);
      child.off('exit', onExit);
      child.off('error', onError);
    };
    const onOut = chunk => {
      stdout += String(chunk);
      const match = stdout.match(/cdp listening on 127\.0\.0\.1:(\d+)/);
      if (!match) return;
      const port = Number(match[1]);
      if (port <= 0) {
        cleanup();
        return reject(new Error(`cdp.mjs reported invalid bound port ${match[1]}`));
      }
      cleanup();
      resolve(port);
    };
    const onErr = chunk => { stderr = (stderr + String(chunk)).slice(-2000); };
    const onExit = (code, signal) => {
      cleanup();
      reject(new Error(`cdp.mjs exited (${code ?? signal}) before listening:\n${stdout}${stderr}`));
    };
    const onError = error => {
      cleanup();
      reject(error);
    };
    child.stdout.on('data', onOut);
    child.stderr?.on('data', onErr);
    child.on('exit', onExit);
    child.on('error', onError);
  });
}

export function eventually(fn, timeoutMs = 8000, what = 'condition did not hold') {
  return waitFor(fn, timeoutMs, what, 10);
}
