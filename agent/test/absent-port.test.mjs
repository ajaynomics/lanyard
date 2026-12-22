// absent-port.mjs's table: each absent peer its own port, none the kernel hands
// out, and no test names one of those numbers but through absentPort().
import assert from 'node:assert/strict';
import test from 'node:test';
import { readdir, readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { ABSENT_PORTS, absentPort, kernelPortRange } from './absent-port.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));

test('each absent peer has its own port, above 1024 and below or above the ports the kernel hands out', async () => {
  const ports = Object.values(ABSENT_PORTS);
  const [low, high] = await kernelPortRange();
  assert.ok(ports.length >= 6, `the table has lost names: ${Object.keys(ABSENT_PORTS).join(', ')}`);
  assert.equal(new Set(ports).size, ports.length, `two names share a port: ${JSON.stringify(ABSENT_PORTS)}`);
  for (const [name, port] of Object.entries(ABSENT_PORTS)) {
    assert.ok(Number.isInteger(port) && port > 1024 && port <= 65535, `${name}: ${port}`);
    assert.ok(port < low || port > high, `${name}'s port ${port} is one the kernel hands out (${low}-${high})`);
    assert.equal(await absentPort(name), port);
  }
});

test('absentPort refuses a name not in the table', async () => {
  await assert.rejects(absentPort('nowhere'), /no absent port named nowhere/);
  await assert.rejects(absentPort('toString'), /no absent port named toString/);
});

test('no test names an absent port\'s number itself', async () => {
  const numbers = Object.values(ABSENT_PORTS).map(String);
  const found = [];
  for (const file of (await readdir(HERE)).filter(name => name.endsWith('.mjs') && name !== 'absent-port.mjs').sort()) {
    const source = await readFile(join(HERE, file), 'utf8');
    for (const number of numbers) if (new RegExp(`\\b${number}\\b`).test(source)) found.push(`${file}: ${number}`);
  }
  assert.deepEqual(found, []);
});
