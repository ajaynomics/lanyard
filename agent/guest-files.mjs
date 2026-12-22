// The guest files a Sprite's image installs (Dockerfile.agent), delivered
// again to a Sprite made from an older image, so a fix to one reaches every
// Sprite at its next start, not only those made after it (docs/computers.md,
// "Guest files"). Each comes from the very repository file the Dockerfile
// copies, at the mode the image gives it, owned by root.
//
// What a Sprite has is told by its version file, a digest of what this
// sidecar would deliver: missing or different means it has older files. It
// is written last, alone, so a set cut short has none and is sent whole again.
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { dirname, join, posix } from 'node:path';
import { fileURLToPath } from 'node:url';

const AGENT = dirname(fileURLToPath(import.meta.url));
const READABLE = 0o644, EXECUTABLE = 0o755;

// Destination, source under agent/ and mode, as Dockerfile.agent's COPY and
// chmod lines say. The image's /opt/agent/package.json is written by its RUN
// line, from no file, and never changes, so it is not here.
export const GUEST_FILES = Object.freeze([
  ['/etc/xdg/openbox/rc.xml', 'guest/openbox-rc.xml', READABLE],
  ['/etc/chromium/policies/managed/agent.json', 'guest/chromium-policy.json', READABLE],
  ['/opt/agent/sprite-relay.mjs', 'sprite-relay.mjs', READABLE],
  ...['server.js', 'spawner.mjs', 'cdp.mjs', 'visit.mjs', 'fill.mjs', 'pay.mjs', 'answer.mjs', 'upload.mjs', 'forget.mjs', 'pdf-text.mjs',
    'payment-target.mjs', 'screenshot.mjs', 'forge-file.py'].map(file => [`/opt/agent/${file}`, `guest/${file}`, READABLE]),
  ['/opt/agent/entrypoint.sh', 'guest/entrypoint.sh', EXECUTABLE]
].map(([path, source, mode]) => Object.freeze({ path, source, mode })));

export const VERSION_FILE = '/opt/agent/.guest-version';

// What a running Sprite loads only when it starts: its desktop server and its
// relay. A refresh that changes one restarts the
// Sprite, once, within its wake; any other file is read when next used.
export const RESTART_FILES = Object.freeze(['/opt/agent/server.js', '/opt/agent/sprite-relay.mjs']);

// Only these folders: never a home folder, root's, SSH's, sudoers, a keyring,
// pi-env or the platform's ready file. A path is normalised before it is
// checked, so `..` cannot climb out of one.
const ALLOWED = ['/opt/agent', '/etc/chromium/policies/managed', '/etc/xdg/openbox'];
export function allowedPath(path) {
  if (typeof path !== 'string' || !path.startsWith('/') || /[\0\n\r]/.test(path)) return false;
  const normal = posix.normalize(path);
  return normal === path && ALLOWED.some(folder => normal.startsWith(`${folder}/`) && normal.length > folder.length + 1);
}

// The platform takes at most 64 a call; a batch is not all or nothing, so
// smaller calls lose less to a failure, and the whole set is sent again anyway.
export const BATCH = 8;

// Relative JS/MJS imports within the delivered guest files.
function relativeImports(file) {
  if (!/\.(?:m?js)$/.test(file.path)) return [];
  const source = file.content.toString('utf8');
  const targets = [];
  for (const match of source.matchAll(/(?:from|\bimport(?:\s*\()?)\s*['"](\.[^'"]+)['"]/g)) {
    targets.push(posix.normalize(posix.join(posix.dirname(file.path), match[1])));
  }
  return targets;
}

// Group files into dependency waves so every module imported by another guest
// file arrives in a strictly earlier files:batch call than its importers. That
// way a refresh cut short between calls never leaves a newly written importer
// referencing a module that has not been delivered yet.
function waveBatches(read) {
  const known = new Set(read.map(file => file.path));
  const deps = new Map();
  const imported = new Set();
  for (const file of read) {
    const fileDeps = [...new Set(relativeImports(file).filter(target => known.has(target)))];
    deps.set(file.path, fileDeps);
    for (const target of fileDeps) imported.add(target);
  }
  const memo = new Map();
  const visiting = new Set();
  const depthOf = path => {
    if (memo.has(path)) return memo.get(path);
    if (visiting.has(path)) throw new Error(`circular guest-file import: ${path}`);
    visiting.add(path);
    const fileDeps = deps.get(path) || [];
    const depth = fileDeps.length === 0 ? 0 : 1 + Math.max(...fileDeps.map(depthOf));
    visiting.delete(path);
    memo.set(path, depth);
    return depth;
  };
  let maxImportedDepth = -1;
  for (const path of imported) maxImportedDepth = Math.max(maxImportedDepth, depthOf(path));
  const waves = new Map();
  for (const file of read) {
    const wave = imported.has(file.path)
      ? depthOf(file.path)
      : Math.max(depthOf(file.path), maxImportedDepth + 1);
    if (!waves.has(wave)) waves.set(wave, []);
    waves.get(wave).push(spec(file.path, file.content, file.mode));
  }
  const batches = [];
  for (const wave of [...waves.keys()].sort((a, b) => a - b)) {
    const specs = waves.get(wave);
    for (let at = 0; at < specs.length; at += BATCH) batches.push(specs.slice(at, at + BATCH));
  }
  return batches;
}

// The files as the platform's files:batch takes them, in calls of BATCH,
// with their version. Refuses the whole set if any path is outside the list.
export async function guestBatches(files = GUEST_FILES) {
  const outside = files.find(file => !allowedPath(file.path));
  if (outside) throw new Error(`guest file outside the allowed folders: ${outside.path}`);
  const read = await Promise.all(files.map(async file => ({ ...file, content: await readFile(join(AGENT, file.source)) })));
  const hash = createHash('sha256');
  for (const file of [...read].sort((a, b) => a.path < b.path ? -1 : 1))
    hash.update(`${file.path}\0${file.mode}\0${file.content.length}\0`).update(file.content);
  const version = hash.digest('hex');
  const batches = waveBatches(read);
  return { version, batches, versionFile: spec(VERSION_FILE, Buffer.from(`${version}\n`), READABLE) };
}

// `mode` is a decimal number on the wire (0o755 is 493).
const spec = (path, content, mode) => ({ path, content_b64: content.toString('base64'), mode, owner: 'root:root' });

// `node guest-files.mjs --version` prints the version file's content, which
// Dockerfile.agent writes into the image, so a new Sprite already matches and
// is not restarted at its first start.
if (process.argv[1] === fileURLToPath(import.meta.url) && process.argv.slice(2).join(' ') === '--version')
  process.stdout.write(Buffer.from((await guestBatches()).versionFile.content_b64, 'base64'));
