// Lazy, read-only mirror of Rails' current memory_lines to ~/notes/<key>.md
// when a conversation's computer is first opened. Never edits the DB and never
// overwrites an existing file (or symlink) on the computer.
import { randomBytes } from 'node:crypto';
import { filesHome } from './files.mjs';

const NOTE_KEY = /^[A-Za-z0-9_.-]{1,64}$/;
// Atomic no-clobber install from staged temp file $1 into $2: leaves any
// existing file, directory, or symlink (including a dangling symlink) untouched,
// and always cleans up $1 while surfacing real write/permission errors loudly.
const INSTALL_IF_ABSENT = [
  'if [ -e "$2" ] || [ -L "$2" ]; then rm -f -- "$1"; exit 0; fi',
  'if (set -C; cat -- "$1" > "$2") 2>/dev/null; then rm -f -- "$1"; exit 0; fi',
  'rc=$?; rm -f -- "$1"; if [ -e "$2" ] || [ -L "$2" ]; then exit 0; fi; exit "$rc"'
].join('\n');

export const validNoteKey = key => typeof key === 'string' && key !== '.' && key !== '..' && NOTE_KEY.test(key);

export async function mirrorNotes(fetchNotes, scope, conversationId, env, context = {}) {
  const home = filesHome(env);
  if (!home || typeof fetchNotes !== 'function') return;
  const reply = await fetchNotes({ actorId: scope.actorId, workspaceId: scope.workspaceId, conversationId: String(conversationId) }, context.abortSignal);
  const notes = Array.isArray(reply?.notes) ? reply.notes.filter(item => item && validNoteKey(item.key) && typeof item.body === 'string') : [];
  if (notes.length === 0) return;
  const dir = `${home.replace(/\/+$/, '')}/notes`;
  const made = await env.exec(['mkdir', '-p', '--', dir], { timeout: 15 }, context);
  if (!made.ok || made.value?.exitCode) throw new Error('notes_dir_failed');
  for (const { key, body } of notes) {
    context.abortSignal?.throwIfAborted();
    const target = `${dir}/${key}.md`;
    const staged = `${dir}/.${key}.${randomBytes(6).toString('hex')}.partial`;
    const wrote = await env.writeFile(staged, Buffer.from(body, 'utf8'), context);
    if (!wrote?.ok) throw new Error('notes_write_failed');
    const placed = await env.exec(['sh', '-c', INSTALL_IF_ABSENT, 'sh', staged, target], { timeout: 15 }, context);
    if (!placed.ok || placed.value?.exitCode) throw new Error('notes_install_failed');
  }
}
