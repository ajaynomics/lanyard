// No test takes a port with listen(0), lets it go and then uses its number for
// a peer that is not there: the kernel hands that port to the next listen(0) or
// connection of a test running alongside, which then answers as the absent
// peer. That race broke tests four times in two weeks (cdp.test.mjs, #1642;
// boxd-bridge.test.mjs, main 105337a0 and #1641). An absent peer's port comes
// from absentPort() in absent-port.mjs instead.
import assert from 'node:assert/strict';
import test from 'node:test';
import { readdir, readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));

// A server's port read (`server.address().port`, or `{ port } = server.address()`)
// and the server then closed at once: by the next statement in the next two
// lines, or by a close on the same line whose callback hands the port on
// (`server.close(() => resolve(port))`). A close that is only defined there,
// or runs at teardown, is not one.
const READ = /(\w+)\.address\(\)\.port|\{\s*port\s*\}\s*=\s*(\w+)\.address\(\)/g;
export function freedPorts(source, file) {
  const lines = source.split('\n'), found = [];
  lines.forEach((line, index) => {
    for (const read of line.matchAll(READ)) {
      const server = read[1] ?? read[2];
      const handsOn = new RegExp(`\\b${server}\\.close\\(\\(\\) => resolve\\(`);
      const closesNext = new RegExp(`^\\s*(await\\s+)?(close\\(\\s*${server}\\s*\\)|${server}\\.close\\(|new Promise\\(resolve => ${server}\\.close\\()`);
      if (handsOn.test(line.slice(read.index)) || lines.slice(index + 1, index + 3).some(next => closesNext.test(next))) {
        found.push(`${file}:${index + 1}: ${line.trim()}`);
      }
    }
  });
  return found;
}

test('no agent test frees a listen(0) port and uses its number for an absent peer', async () => {
  const files = (await readdir(HERE)).filter(name => name.endsWith('.mjs') && name !== 'no-freed-ports.test.mjs').sort();
  let reads = 0;
  const found = [];
  for (const file of files) {
    const source = await readFile(join(HERE, file), 'utf8');
    reads += source.match(READ)?.length ?? 0;
    found.push(...freedPorts(source, `agent/test/${file}`));
  }
  assert.ok(reads >= 50, `the scan has stopped seeing servers' ports (${reads} reads)`);
  assert.deepEqual(found, []);
});

test('the scan sees each shape the race has taken', () => {
  const boxd = 'const closed = createServer();\nawait listen(closed);\nconst port = String(closed.address().port);\nawait close(closed);\n';
  // cdp.test.mjs before #1642, as it was.
  const freePort = "const freePort = () => new Promise(resolve => { const server = createTcpServer().listen(0, '127.0.0.1', () => { const { port } = server.address(); server.close(() => resolve(port)); }); });\n";
  // fill.test.mjs's no-browser test before this PR.
  const fill = "const closed = createHttpServer();\nawait new Promise(resolve => closed.listen(0, '127.0.0.1', resolve));\nconst { port } = closed.address();\nawait new Promise(resolve => closed.close(resolve));\n";
  // Held for the test, and a close only defined: neither frees the port.
  const held = 'const server = createServer();\nawait listen(server);\nt.after(() => close(server));\nconst port = server.address().port;\n';
  const closer = '  return { port: server.address().port, close: () => new Promise(resolve => { server.close(resolve); }) };\n';
  assert.deepEqual(freedPorts(boxd, 'boxd'), ['boxd:3: const port = String(closed.address().port);']);
  assert.equal(freedPorts(freePort, 'freePort').length, 1);
  assert.deepEqual(freedPorts(fill, 'fill'), ["fill:3: const { port } = closed.address();"]);
  assert.deepEqual([...freedPorts(held, 'held'), ...freedPorts(closer, 'closer')], []);
});
