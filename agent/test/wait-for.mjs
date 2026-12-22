import { setTimeout as pause } from 'node:timers/promises';

export const BOUND_MS = 10_000;

const describe = what => (typeof what === 'function' ? what() : what);

// Waits for a promise to settle or polls a check function until truthy,
// throwing with `what` once `ms` has elapsed so a timed-out wait never
// returns undefined or carries on silently.
export async function waitFor(target, ms, what, interval = 50) {
  if (typeof target !== 'function') {
    let timer;
    try {
      return await Promise.race([
        target,
        new Promise((_, reject) => {
          timer = setTimeout(() => reject(new Error(`${describe(what)} after ${ms / 1000}s`)), ms);
        }),
      ]);
    } finally {
      clearTimeout(timer);
    }
  }
  const deadline = Date.now() + ms;
  for (;;) {
    const value = await target();
    if (value) return value;
    const remaining = deadline - Date.now();
    if (remaining <= 0) throw new Error(`${describe(what)} after ${ms / 1000}s`);
    await pause(Math.min(interval, remaining));
  }
}
