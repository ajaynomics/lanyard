// The sidecar's half of reading a PDF (agent/files.mjs) against a local
// stand-in Sprite running the real agent/guest/pdf-text.mjs with real
// poppler (pdftotext, pdftoppm) and tesseract (eng) on PATH; no fake
// binaries or fallback. Dockerfile.agent's packages and /opt/agent/pdf-text.mjs
// layout are checked by test/computer_image_test.rb and agent/test/guest-files.test.mjs.
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync, spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { appendFile, copyFile, mkdir, symlink, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { saveFile } from '../files.mjs';
import { privateDir } from './processes.mjs';

const GUEST_PDF_TEXT = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest', 'pdf-text.mjs');
const fixture = name => new Uint8Array(readFileSync(new URL(`fixtures/${name}`, import.meta.url)));
const reply = result => JSON.parse(result.output.map(part => part.text).join(''));
let calls = 0;

// A local stand-in Sprite: maps /home/agent and /opt/agent into a private temp
// directory and runs the real agent/guest/pdf-text.mjs.
async function computer(_t, { prepare } = {}) {
  const dir = await privateDir('omakase-pdf-reader-');
  const home = join(dir, 'home');
  const opt = join(dir, 'opt', 'agent');
  await mkdir(home, { recursive: true });
  await mkdir(opt, { recursive: true });
  await copyFile(GUEST_PDF_TEXT, join(opt, 'pdf-text.mjs'));
  if (prepare) execFileSync('sh', ['-c', prepare.replaceAll('/opt/agent', opt).replaceAll('/home/agent', home)]);
  const pathEnv = process.env.PATH || '/usr/bin:/bin';
  const mapPath = value => typeof value === 'string'
    ? value.replace(/^\/home\/agent(?=\/|$)/, home).replace(/^\/opt\/agent(?=\/|$)/, opt)
    : value;
  const unmap = text => text.replaceAll(opt, '/opt/agent').replaceAll(home, '/home/agent');
  const exec = (argv, options = {}) => new Promise(resolve => {
    const [rawProgram, ...rawArgs] = argv;
    const program = rawProgram === 'node' ? process.execPath : rawProgram;
    const args = rawArgs.map(mapPath);
    const child = spawn(program, args, { cwd: home, env: { PATH: pathEnv, HOME: home, LANG: 'C.UTF-8' }, stdio: ['ignore', 'pipe', 'pipe'] });
    child.stdout.setEncoding('utf8').on('data', chunk => options.onOutput?.(unmap(chunk), undefined, { stream: 'stdout' }));
    child.stderr.setEncoding('utf8').on('data', chunk => options.onOutput?.(unmap(chunk), undefined, { stream: 'stderr' }));
    child.on('error', error => resolve({ ok: false, error: { code: 'spawn_error', message: error.message } }));
    child.on('close', code => resolve({ ok: true, value: { exitCode: code } }));
  });
  return {
    id: `sprites:pdf-reader-local-${++calls}`,
    cwd: '/home/agent',
    exec,
    writeFile: async (path, bytes) => { await writeFile(mapPath(path), bytes); return { ok: true }; },
    appendFile: async (path, bytes) => { await appendFile(mapPath(path), bytes); return { ok: true }; }
  };
}

const read = async (env, bytes, name = 'invoice.pdf') =>
  reply(await saveFile(async () => bytes, { taskId: 't', callId: `c${++calls}` }, { file: { name, type: 'application/pdf' } }, { env }, {}));

test('a text PDF returns its words, and a scanned page is read by OCR', async t => {
  const env = await computer(t);
  const text = await read(env, fixture('text.pdf'));
  assert.match(text.text, /Invoice 4417: three blue widgets/);
  assert.equal(text.read_by_ocr, undefined);

  const scan = await read(env, fixture('scan.pdf'), 'scan.pdf');
  assert.deepEqual(scan.read_by_ocr, [1]);
  assert.match(scan.text, /Invoice\s+4417/);
});

test('a reader that fails says how: the command, its exit code and what it wrote', async t => {
  const env = await computer(t);
  const broken = await read(env, new TextEncoder().encode('this is not a PDF\n'));
  assert.match(broken.note, /pdftotext exited with code [1-9]/);
  assert.match(broken.note, /the reader exited with code 1; it wrote: \S/);
  assert.doesNotMatch(broken.note, /did not answer/);
});

test('a computer made from an image without the reader says it must be made again', async t => {
  const env = await computer(t, { prepare: 'rm /opt/agent/pdf-text.mjs' });
  const stale = await read(env, fixture('text.pdf'));
  assert.match(stale.note, /has no PDF reader: it was made from an image older than the reader, and must be made again/);
  assert.match(stale.note, /Cannot find module/);
});

test('missing poppler or tesseract on PATH fails loudly instead of falling back to fakes', async t => {
  const minimalBin = await privateDir('omakase-no-pdf-tools-');
  const resolveCmd = cmd => execFileSync('sh', ['-c', `command -v ${cmd}`], { encoding: 'utf8' }).trim();
  for (const cmd of ['mkdir', 'df', 'mv', 'rm']) await symlink(resolveCmd(cmd), join(minimalBin, cmd));
  const realPdftotext = resolveCmd('pdftotext');
  const realPdftoppm = resolveCmd('pdftoppm');
  const savedPath = process.env.PATH;
  process.env.PATH = minimalBin;
  try {
    const env = await computer(t);
    const noPoppler = await read(env, fixture('text.pdf'));
    assert.equal(noPoppler.text, undefined);
    assert.match(noPoppler.note, /pdftotext is not on this computer\./);

    await symlink(realPdftotext, join(minimalBin, 'pdftotext'));
    await symlink(realPdftoppm, join(minimalBin, 'pdftoppm'));
    const noTesseract = await read(env, fixture('scan.pdf'), 'scan.pdf');
    assert.equal(noTesseract.text, undefined);
    assert.match(noTesseract.note, /tesseract is not on this computer\./);
  } finally {
    process.env.PATH = savedPath;
  }
});
