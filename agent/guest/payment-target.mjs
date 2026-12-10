import { createHash } from 'node:crypto';
import { homedir } from 'node:os';
import { join } from 'node:path';

export const paymentTab = join(homedir(), '.visit-payment-tab');
export const paymentCheck = 'foreground-checkout-v1';
export const checkoutProof = value => typeof value === 'string' && /^[a-f0-9]{64}$/.test(value);

export function checkoutOrigin(address) {
  if (typeof address !== 'string' || /[\\\t\r\n]/.test(address)) return null;
  try {
    const url = new URL(address);
    return url.protocol === 'https:' && !url.username && !url.password ? url.origin : null;
  } catch { return null; }
}

function documentKey({ frameTree }) {
  const { id, loaderId } = frameTree?.frame ?? {};
  return /^[\w-]+$/.test(id ?? '') && /^[\w-]+$/.test(loaderId ?? '') ? `${id}/${loaderId}` : null;
}

// An isolated world sees the browser's focus state, not methods the page
// can overwrite. The loader protects the document across a same-tab reload.
export async function foregroundCheckout(send, browser, tab, origin) {
  if (typeof browser !== 'string' || !browser || !origin) return null;
  const tree = await send('Page.getFrameTree');
  const root = documentKey(tree);
  if (!root) return null;
  const { executionContextId } = await send('Page.createIsolatedWorld', { frameId: tree.frameTree.frame.id, worldName: 'agent-payment-check' });
  if (!Number.isInteger(executionContextId)) return null;
  const seen = await send('Runtime.evaluate', { contextId: executionContextId, returnByValue: true,
    expression: '[location.href, document.visibilityState, document.hasFocus(), globalThis.origin]' });
  const [url, visibility, focused, actualOrigin] = Array.isArray(seen.result?.value) ? seen.result.value : [];
  if (visibility !== 'visible' || focused !== true || actualOrigin !== origin || checkoutOrigin(url) !== origin ||
      root !== documentKey(await send('Page.getFrameTree'))) return null;
  const proof = createHash('sha256').update(JSON.stringify([browser, tab, root, url])).digest('hex');
  return { root, url, proof };
}
