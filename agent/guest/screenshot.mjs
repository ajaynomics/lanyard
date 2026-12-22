// Bounded JPEG screenshot step-down shared by visit.mjs, server.js and
// browser.mjs's headless fallback: tries falling JPEG qualities and scales
// until the base64 fits SHOT_LIMIT (40,000 chars, ~30 KB raw).
export const SHOT_LIMIT = 40_000;
export const SHOT_TRIES = Object.freeze([
  Object.freeze({ quality: 80, scale: 1 }),
  Object.freeze({ quality: 60, scale: 0.75 }),
  Object.freeze({ quality: 45, scale: 0.6 }),
  Object.freeze({ quality: 35, scale: 0.45 }),
  Object.freeze({ quality: 30, scale: 0.3 }),
]);

// Calls `capture({ quality, scale })` (returning base64 text or raw bytes)
// across `tries` and returns the first base64 string within `limit` chars,
// or '' when none fits.
export async function boundedScreenshot(capture, { limit = SHOT_LIMIT, tries = SHOT_TRIES } = {}) {
  for (const step of tries) {
    const shot = await capture(step);
    if (shot === undefined || shot === null) continue;
    const data = typeof shot === 'string' ? shot : Buffer.from(shot).toString('base64');
    if (data.length <= limit) return data;
  }
  return '';
}
