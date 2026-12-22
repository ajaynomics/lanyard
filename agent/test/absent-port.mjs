// Ports where nothing listens, for tests of a peer that is not there.
//
// A port found free with listen(0) and let go is anyone's: the test files run
// alongside one another (--test-concurrency), and the kernel hands that same
// port to the next listen(0) or outgoing connection, which then answers as the
// absent peer (main 105337a0: boxd-bridge.test.mjs 0 !== 1). Holding a socket
// on it does not keep another listen() off it either: libuv sets SO_REUSEADDR
// (#1642). So each absent peer has its own fixed port here, below the ports the
// kernel hands out (net.ipv4.ip_local_port_range), and only the test that
// names it may ever listen there (cdp.test.mjs brings its display up): one
// name, one port, in this table alone.
import { readFile } from 'node:fs/promises';

export const ABSENT_PORTS = Object.freeze({
  'cdp.mjs display': 26577, // X display 20577: cdp.mjs probes TCP 6000 + n
  'boxd wake browser': 26578,
  'boxd screen': 26579,
  'boxd desk server': 26580,
  'boxd desk browser': 26581,
  'fill no browser': 26582
});

export async function kernelPortRange() {
  const [low, high] = (await readFile('/proc/sys/net/ipv4/ip_local_port_range', 'utf8')).trim().split(/\s+/).map(Number);
  if (!Number.isInteger(low) || !Number.isInteger(high)) throw new Error('net.ipv4.ip_local_port_range could not be read');
  return [low, high];
}

// The port named in ABSENT_PORTS, refused if the kernel could hand it out.
export async function absentPort(name) {
  if (!Object.hasOwn(ABSENT_PORTS, name)) throw new Error(`no absent port named ${name}: add one to ABSENT_PORTS`);
  const port = ABSENT_PORTS[name];
  const [low, high] = await kernelPortRange();
  if (port >= low && port <= high) throw new Error(`the absent port ${port} (${name}) is one the kernel hands out (${low}-${high})`);
  return port;
}
