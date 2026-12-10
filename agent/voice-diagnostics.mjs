import { randomUUID } from 'node:crypto';
import { VOICE_SPEAKER_SECTION } from './phone-scope.mjs';

const HANDOFF_WINDOW = 30_000;
const MAX_WAITING = 64;
// Bound receipts before the reply independently checks its encoded byte size.
const MAX_SENDS = 48;
const MAX_WIRE_BODY = 8 * 1024 * 1024;

export function claudeSpeakerState(body, projected) {
  if (typeof body !== 'string' || body.length > MAX_WIRE_BODY) return 'unknown';
  try {
    const request = JSON.parse(body);
    if (!Array.isArray(request?.messages) || (request.thread !== undefined && request.thread?.type !== 'create')) return 'unknown';
    if (!Array.isArray(request.system) || request.system.some(block => block?.type !== 'text' || typeof block.text !== 'string')) return 'unknown';
    const contains = request.system.some(block => `\n\n${block.text}\n\n`.includes(`\n\n${VOICE_SPEAKER_SECTION}\n\n`));
    if (contains) return projected ? 'present' : 'unknown';
    return 'absent';
  } catch { return 'unknown'; }
}

// Stage scalars only until the existing private reply poll can carry them to
// Rails. No durable sidecar state, reader, model history, or transport retry.
export class VoiceDiagnostics {
  #waiting = new Map();

  observe(conversationId, voice, marker) {
    const { inputId, taskId, proof, placedInputs } = voice;
    if (![inputId, taskId, placedInputs].every(n => Number.isSafeInteger(n) && n > 0)) return;
    const key = `${conversationId}:${inputId}`;
    let row = this.#waiting.get(key);
    if (!row) {
      if (this.#waiting.size >= MAX_WAITING) return;
      row = { conversationId, submissionId: proof.submissionId, sends: 0, generations: {},
        expires: setTimeout(() => this.#waiting.delete(key), HANDOFF_WINDOW).unref() };
      this.#waiting.set(key, row);
    }
    if (row.submissionId !== proof.submissionId) return;
    if (row.latest !== taskId) {
      row.latest = taskId;
      row.answerId = undefined;
    }
    if (!marker || row.sends >= MAX_SENDS) return;
    const attempts = row.generations[taskId] ??= {};
    attempts[randomUUID()] = [marker, placedInputs];
    row.sends++;
  }

  // Durable already publishes the terminal task as part of its stored commit.
  // Keep only the answer identifier for waiting Voice work; never look it up
  // in storage from the reply poll or retain the published task record.
  committed({ changes }) {
    if (this.#waiting.size === 0) return;
    for (const change of changes) {
      if (change.type !== 'task') continue;
      const task = change.value;
      if (task.kind !== 'pi.generation' || task.state.status !== 'terminal' || task.state.outcome.status !== 'completed') continue;
      const answerId = task.state.outcome.result?.entryId;
      if (!Number.isSafeInteger(answerId) || answerId < 1) continue;
      for (const row of this.#waiting.values()) {
        if (row.conversationId === task.conversationId && row.latest === task.id) row.answerId = answerId;
      }
    }
  }

  forReply(conversationId, submission, entry, answer) {
    const row = this.#waiting.get(`${conversationId}:${submission.id}`);
    if (!row || entry.data?.phoneChat !== true || row.submissionId !== entry.data.humanPrincipal?.submissionId) return undefined;
    const { latest, submissionId, answerId } = row;
    let replyGeneration;
    if (submission.status === 'done') {
      if (!answer || answerId === undefined || answerId !== submission.answer) return undefined;
      replyGeneration = String(latest);
    }
    const generations = { ...row.generations };
    if (replyGeneration) generations[replyGeneration] ??= {};
    if (Object.keys(generations).length === 0) return undefined;
    return { submissionId, generations, ...(replyGeneration ? { replyGeneration } : {}) };
  }

  close() {
    for (const { expires } of this.#waiting.values()) clearTimeout(expires);
    this.#waiting.clear();
  }
}
