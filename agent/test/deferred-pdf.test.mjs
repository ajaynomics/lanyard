import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { access, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { promisify } from 'node:util';
import { saveFile, saveHeld } from '../files.mjs';
import { extract } from '../guest/pdf-text.mjs';

const PDF_READER = '/opt/agent/pdf-text.mjs';
const HOME = '/home/agent';
const SCAN = await readFile(new URL('fixtures/scan.pdf', import.meta.url));
const WORDS = 'Fictional invoice 4417.';
const execute = promisify(execFile);
const CALL = { actorId: '1', workspaceId: '2', conversationId: '3', taskId: 'turn', callId: 'call' };
const file = { name: 'scan.pdf', type: 'application/pdf', size: SCAN.length };
const found = { ...file, held: 0 };
const reply = result => JSON.parse(result.output[0].text);

// Write to a real scratch directory. The stand-in runs the shipped reader's
// extraction code, swapping only its three external PDF/OCR commands.
async function computer(t) {
  const home = await mkdtemp(join(tmpdir(), 'saved-scan-'));
  t.after(() => rm(home, { recursive: true, force: true }));
  const runs = [], pdfRuns = [];
  const onDisk = path => path === HOME || path.startsWith(`${HOME}/`) ? home + path.slice(HOME.length) : path;
  const pdfExec = async (command, args) => {
    pdfRuns.push(command);
    if (command === 'pdftotext') {
      assert.ok((await readFile(args.at(-2))).equals(SCAN), 'the scan differs');
      return '\f'; // The checked-in fictional scan has no text layer.
    }
    if (command === 'pdftoppm') {
      assert.ok((await readFile(args.at(-2))).equals(SCAN), 'the scan differs');
      await writeFile(`${args.at(-1)}.png`, 'fixture page');
      return '';
    }
    assert.equal(command, 'tesseract');
    assert.equal(await readFile(args[0], 'utf8'), 'fixture page');
    return `${WORDS}\n`;
  };
  const env = { id: 'sprites:as-test-c3',
    async exec(argv, options) {
      runs.push(argv);
      const [command, ...args] = argv;
      if (command === 'node') {
        assert.equal(args[0], PDF_READER);
        const answer = await extract(onDisk(args[1]), { exec: pdfExec, scratch: home });
        options.onOutput(JSON.stringify(answer), {}, { stream: 'stdout' });
      } else {
        assert.ok(['mkdir', 'df', 'mv'].includes(command), `unexpected save command: ${command}`);
        const { stdout } = await execute(command, args.map(onDisk));
        options.onOutput?.(stdout, {}, { stream: 'stdout' });
      }
      return { ok: true, value: { exitCode: 0 } };
    },
    async writeFile(path, bytes) { await writeFile(onDisk(path), bytes); return { ok: true }; }
  };
  return { env, onDisk, runs, pdfRuns };
}

for (const [name, source, tool] of [
  ['Donna Docs found file', 'found', 'mcp__donna_docs__find_document'],
  ['held attachment', 'held', undefined],
  ['Gmail get_attachment', 'single', 'mcp__gmail__get_attachment'],
  ['Gmail get_attachment under a renamed connector', 'single', 'mcp__work_mail__get_attachment']
]) test(`${name}: save the scan without starting OCR, then read it explicitly`, async t => {
  const { env, onDisk, runs, pdfRuns } = await computer(t);
  const asked = [];
  const fetchFile = async data => { asked.push(data); return SCAN; };
  const call = { ...CALL, tool };
  let answer;
  if (source === 'held') [answer] = await saveHeld(fetchFile, call, [found], env, {});
  else if (source === 'found') [answer] = reply(await saveFile(fetchFile, call, { found_files: [found] }, { env }, {})).found_files;
  else answer = reply(await saveFile(fetchFile, call, { message_id: 'm1', file }, { env }, {}));

  assert.deepEqual(asked.map(it => it.index), [source === 'single' ? undefined : 0]);
  assert.match(answer.saved, /^\/home\/agent\/files\/[0-9a-f]{10}\/scan\.pdf$/);
  assert.ok((await readFile(onDisk(answer.saved))).equals(SCAN), 'the saved scan differs');
  assert.deepEqual(runs.map(it => it[0]), ['mkdir', 'df', 'mv'], 'saving runs no PDF reader');
  assert.deepEqual(pdfRuns, [], 'saving neither extracts text nor draws or OCRs a page');
  assert.equal(answer.full_text, undefined);
  assert.equal(answer.read_by_ocr, undefined);
  assert.equal(answer.text, undefined);
  await assert.rejects(access(onDisk(`${answer.saved}.txt`)), { code: 'ENOENT' });

  let output;
  await env.exec(['node', PDF_READER, answer.saved], { onOutput: text => { output = JSON.parse(text); } });
  assert.deepEqual(pdfRuns, ['pdftotext', 'pdftoppm', 'tesseract']);
  assert.deepEqual(output.ocr, [1]);
  assert.equal(output.text, `--- page 1 ---\n${WORDS}`);
  assert.equal(await readFile(onDisk(`${answer.saved}.txt`), 'utf8'), output.text);
  assert.ok((await readFile(onDisk(answer.saved))).equals(SCAN), 'reading leaves the original byte for byte');
});
