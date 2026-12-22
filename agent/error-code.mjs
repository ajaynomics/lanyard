// What failed, as a class an error report is grouped by: the transport's code
// (ECONNREFUSED, UND_ERR_SOCKET) or the name of the deepest cause, never its words.
export const shaped = value => typeof value === 'string' && /^[\w.-]{1,64}$/.test(value) ? value : undefined;
export function errorCode(error) {
  let deepest = error;
  for (let depth = 0; depth < 5 && deepest?.cause instanceof Error; depth++) deepest = deepest.cause;
  return shaped(deepest?.code) ?? shaped(deepest?.name) ?? 'Error';
}

// Terminal 4xx HTTP rejections (excluding 408 timeout and 429 rate limit) stop
// callback retries at once rather than waiting out the deadline.
export const terminalClientError = error => Number.isInteger(error?.status) && error.status >= 400 && error.status < 500 &&
  error.status !== 408 && error.status !== 429;

// An error whole, for a log line: its class and message as raised, then the HTTP status, code and
// cause the message leaves out, so a revoked token (HTTP 401) reads apart from an outage.
// A DOMException's numeric code is a legacy constant (AbortError is 20), so it is left out.
export function formatError(error, depth = 0) {
  let text;
  try { text = String(error); } catch { text = Object.prototype.toString.call(error); }
  if (Number.isInteger(error?.status)) text += ` (HTTP ${error.status})`;
  if (error?.code != null && error.code !== '' && !(error instanceof DOMException)) text += ` (${error.code})`;
  if (error?.cause != null && depth < 3) text += ` (cause: ${formatError(error.cause, depth + 1)})`;
  return text;
}
