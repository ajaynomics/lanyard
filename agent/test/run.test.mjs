import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { cgroupMemoryLimitBytes, testConcurrency } from './run.mjs';

test('testConcurrency caps Node test workers inside memory-limited cgroups', () => {
  const gib = 1024 * 1024 * 1024;
  assert.equal(testConcurrency({ env: {}, cgroupBytes: 4 * gib }), 3);
  assert.equal(testConcurrency({ env: {}, cgroupBytes: 2 * gib }), 1);
  assert.equal(testConcurrency({ env: {}, cgroupBytes: 16 * gib }), 8);
  assert.equal(testConcurrency({ env: {}, cgroupBytes: null }), 8);
  assert.equal(testConcurrency({ env: { NODE_TEST_CONCURRENCY: '5' }, cgroupBytes: 4 * gib }), 5);
});

test('cgroupMemoryLimitBytes picks the lower of memory.high and memory.max', () => {
  const dir = mkdtempSync(join(tmpdir(), 'cg-test-'));
  try {
    const procFile = join(dir, 'cgroup');
    writeFileSync(procFile, '0::/worker.scope\n');
    const cgDir = join(dir, 'sys', 'worker.scope');
    mkdirSync(cgDir, { recursive: true });
    writeFileSync(join(cgDir, 'memory.high'), '4294967296\n');
    writeFileSync(join(cgDir, 'memory.max'), '6442450944\n');

    assert.equal(cgroupMemoryLimitBytes(procFile, join(dir, 'sys')), 4294967296);

    writeFileSync(join(cgDir, 'memory.high'), 'max\n');
    assert.equal(cgroupMemoryLimitBytes(procFile, join(dir, 'sys')), 6442450944);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
