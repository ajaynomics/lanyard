// Whether a pi-env daemon connection is idle, for the sidecar's end of a computer bridge
// (computers.mjs bridgeTransport): `onIdle` runs once no request has been in flight for
// `idleMs`, and never while one is, however long it runs; `stop` ends the wait.
//
// Daemon frames: u32 length, u8 type, u32 request id, ... (pi-env
// docs/protocol.md). Requests (1) start work, results (2) and errors (3) end
// it; pings (6) are not activity. Before the daemon's sync line, stdout is
// not framed, so we only start reading frames after it.
export function activity(idleMs, onIdle) {
  const inFlight = new Set();
  let timer;
  const arm = () => { clearTimeout(timer); if (inFlight.size === 0) timer = setTimeout(onIdle, idleMs); };
  const reader = () => {
    let buffer = Buffer.alloc(0);
    return (chunk, each) => {
      buffer = Buffer.concat([buffer, chunk]);
      while (buffer.length >= 9) {
        const length = buffer.readUInt32BE(0);
        if (buffer.length < 4 + length) break;
        each(buffer[4], buffer.readUInt32BE(5));
        buffer = buffer.subarray(4 + length);
      }
    };
  };
  const fromClient = reader(), fromDaemon = reader();
  let synced = false, pending = Buffer.alloc(0);
  arm();
  return {
    stop: () => clearTimeout(timer),
    client(chunk) {
      fromClient(chunk, (type, id) => { if (type === 1) { inFlight.add(id); arm(); } });
    },
    daemon(chunk) {
      if (!synced) {
        pending = Buffer.concat([pending, chunk]);
        const end = pending.indexOf('\n', pending.indexOf('PI-ENV '));
        if (pending.indexOf('PI-ENV ') < 0 || end < 0) return;
        synced = true;
        chunk = pending.subarray(end + 1);
      }
      fromDaemon(chunk, (type, id) => { if (type === 2 || type === 3) { inFlight.delete(id); arm(); } });
    }
  };
}
