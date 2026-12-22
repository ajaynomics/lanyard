#!/usr/bin/env node
// Runs the sidecar test suite with cgroup-aware concurrency so a 4 GiB worker
// scope does not spawn 8 parallel Node/Chromium runners into memory.high
// reclaim throttling. Honors AGY_TEST_LOCK via non-blocking flock when set.
import { readFileSync, readdirSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const BYTES_PER_WORKER = 1024 * 1024 * 1024;
const HEADROOM_BYTES = 1024 * 1024 * 1024;
const DEFAULT_CONCURRENCY = 8;

export function cgroupMemoryLimitBytes(procCgroup = '/proc/self/cgroup', sysRoot = '/sys/fs/cgroup') {
  try {
    const line = readFileSync(procCgroup, 'utf8').split('\n').find(l => l.startsWith('0::'));
    if (!line) return null;
    const dir = join(sysRoot, line.slice(3));
    const values = [];
    for (const name of ['memory.high', 'memory.max']) {
      try {
        const raw = readFileSync(join(dir, name), 'utf8').trim();
        if (/^\d+$/.test(raw)) values.push(Number(raw));
      } catch { /* ignore unreadable limit */ }
    }
    return values.length ? Math.min(...values) : null;
  } catch {
    return null;
  }
}

export function testConcurrency({ env = process.env, cgroupBytes = cgroupMemoryLimitBytes() } = {}) {
  const explicit = String(env.NODE_TEST_CONCURRENCY ?? '').trim();
  if (/^[1-9]\d*$/.test(explicit)) return Number(explicit);
  if (!cgroupBytes || cgroupBytes <= 0) return DEFAULT_CONCURRENCY;
  const budget = Math.max(cgroupBytes - HEADROOM_BYTES, BYTES_PER_WORKER);
  const cap = Math.max(Math.floor(budget / BYTES_PER_WORKER), 1);
  return Math.min(DEFAULT_CONCURRENCY, cap);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const testDir = dirname(fileURLToPath(import.meta.url));
  const extraFlags = [];
  const fileArgs = [];
  for (const arg of process.argv.slice(2)) {
    if (arg.startsWith('-')) extraFlags.push(arg);
    else if (arg !== 'test/*.test.mjs') fileArgs.push(arg);
  }
  const targets = fileArgs.length ? fileArgs : readdirSync(testDir)
    .filter(f => f.endsWith('.test.mjs'))
    .sort()
    .map(f => join('test', f));
  const concurrency = testConcurrency();
  const hasTimeout = extraFlags.some(f => f.startsWith('--test-timeout='));
  const hasForceExit = extraFlags.includes('--test-force-exit');
  const nodeArgs = [
    '--import', './test/local-only.mjs',
    '--test',
    `--test-concurrency=${concurrency}`,
    ...(hasTimeout ? [] : ['--test-timeout=300000']),
    ...(hasForceExit ? [] : ['--test-force-exit']),
    ...extraFlags,
    ...targets
  ];

  const lockPath = String(process.env.AGY_TEST_LOCK ?? '').trim();
  let res;
  if (lockPath) {
    mkdirSync(dirname(lockPath), { recursive: true });
    res = spawnSync('flock', ['-n', lockPath, process.execPath, ...nodeArgs], { stdio: 'inherit' });
    if (res.status === 1 && !res.signal) {
      // Distinguish flock busy from test failure by probing non-blocking lock once.
      const busy = spawnSync('flock', ['-n', lockPath, 'true'], { stdio: 'ignore' });
      if (busy.status !== 0) {
        process.stderr.write(`Another test run is active in this worker (lock: ${lockPath}). Wait for it to finish before starting a second suite.\n`);
      }
    }
  } else {
    res = spawnSync(process.execPath, nodeArgs, { stdio: 'inherit' });
  }
  process.exit(res.status ?? 1);
}
