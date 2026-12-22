import { setTimeout as wait } from 'node:timers/promises';

// Waits `ms`, or less if `signal` aborts first. It then resolves, not rejects: the caller
// says why it stopped (signal.throwIfAborted()), so a stopped call ends as it always has, only sooner. A plain timer
// held a Cancel for its whole pause.
export async function abortablePause(ms, signal) {
  try {
    await wait(ms, undefined, { signal });
  } catch (error) {
    if (error?.name !== 'AbortError') throw error;
  }
}
