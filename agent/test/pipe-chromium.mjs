// A stand-in for Chromium on --remote-debugging-pipe, as cdp.mjs starts it:
// messages in on fd 3 and out on fd 4, each JSON ending in a NUL byte. Cold
// until a file named `boot` is in its HOME, as Chromium is for seconds after
// it starts: until then it reads nothing, so what cdp.mjs writes waits in the
// pipe. Then it answers Browser.getVersion and Target.getTargets, as Chromium
// does, and anything else with an error. A file named `crash` closes it, as a
// crash does, taking `boot` with it, so the next start is cold too. It says
// on stderr when it starts.
import { existsSync, rmSync, watch } from 'node:fs';
import { Socket } from 'node:net';
import { join } from 'node:path';

const boot = join(process.env.HOME, 'boot'), crash = join(process.env.HOME, 'crash');
const die = () => {
  crashing.close();
  rmSync(boot, { force: true });
  rmSync(crash, { force: true });
  process.exit(1);
};
// Watch and check for crash before announcing started so a caller writing
// crash as soon as it sees `started` never races the watcher registration.
const crashing = watch(process.env.HOME, () => { if (existsSync(crash)) die(); });
if (existsSync(crash)) die();
process.stderr.write('pipe-chromium: started\n');
if (!existsSync(boot)) await new Promise(resolve => {
  const watcher = watch(process.env.HOME, () => { if (existsSync(boot)) { watcher.close(); resolve(); } });
  if (existsSync(boot)) { watcher.close(); resolve(); }
});
// Pipes, read and written as streams: a file stream's read blocks a thread, and exit with it.
const out = new Socket({ fd: 4, readable: false, writable: true });
const answers = { 'Browser.getVersion': { product: 'PipeChromium/1.0', protocolVersion: '1.3', userAgent: 'PipeChromium' },
  'Target.getTargets': { targetInfos: [] } };
let buffer = Buffer.alloc(0);
new Socket({ fd: 3, readable: true, writable: false }).on('data', chunk => {
  buffer = Buffer.concat([buffer, chunk]);
  for (let end = buffer.indexOf(0); end >= 0; end = buffer.indexOf(0)) {
    const { id, method } = JSON.parse(buffer.subarray(0, end).toString('utf8'));
    buffer = buffer.subarray(end + 1);
    const result = answers[method];
    out.write(`${JSON.stringify(result ? { id, result } : { id, error: { code: -32601, message: `'${method}' wasn't found` } })}\0`);
  }
}).on('end', () => process.exit(0));
