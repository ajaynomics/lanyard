// An approved payment (Rails' Tool::PayByCard): its one-time card comes from
// Rails once (POST /agent/cards), which asks Link for it then, and goes
// straight to agent/guest/pay.mjs on the agent's Sprite, in that one
// command's environment. It is never part of the tool's output, an error or
// a log line: the model reads which fields were filled on which page, and the
// card's brand and last four digits that Rails already gave it.

import { checkoutOrigin, checkoutProof, paymentCheck } from './guest/payment-target.mjs';

const PAY = '/opt/agent/pay.mjs';
const MAX_ANSWER = 64 * 1024;
const textResult = text => ({ output: [{ type: 'text', text }] });
const refused = text => ({ ...textResult(text), isError: true });

const CHECKOUT_CHANGED = 'The screen could not verify the checkout tab in front. Open the intended checkout with visit_website and keep it in front. If the screen is older, ask an operator to update it.';

async function onScreen(env, mode, values, context) {
  let answer = '';
  try {
    const ran = await env.onScreen(['node', PAY, mode], { timeout: 40, env: values,
      onOutput: (text, _ctx, info) => { if (info?.stream !== 'stderr' && answer.length < MAX_ANSWER) answer += text; } }, context);
    return ran?.ok && ran.value?.exitCode === 0 ? JSON.parse(answer) : null;
  } catch (error) {
    console.error(`card: pay helper ${mode} failed (${error?.name ?? 'Error'})`);
    return null;
  }
}

export async function fillCard(card, call, result, { env }, context) {
  if (!env?.id?.startsWith('sprites:') || typeof env.onScreen !== 'function') return refused('This agent\'s computer has no screen to pay on.');
  if (typeof card !== 'function') return refused('Payments are not set up here.');
  const origin = checkoutOrigin(call.arguments?.checkout_url);
  if (!origin) return refused(CHECKOUT_CHANGED);
  const site = new URL(origin).hostname.replace(/\.$/, '');
  if (typeof result?.site !== 'string' || result.site.toLowerCase().replace(/\.$/, '') !== site) return refused(CHECKOUT_CHANGED);
  const check = async () => {
    const reply = await onScreen(env, '--checkout-check', { AGENT_PAYMENT_ORIGIN: origin }, context);
    if (reply?.ok === true && reply.check === paymentCheck && checkoutProof(reply.proof)) return reply.proof;
  };
  const proof = await check();
  if (!proof) return refused(CHECKOUT_CHANGED);

  let secret;
  try {
    secret = await card({ actorId: call.actorId, workspaceId: call.workspaceId, conversationId: call.conversationId,
      taskId: call.taskId, callId: call.callId }, context.abortSignal);
  } catch (error) {
    console.error(`card: redeem failed (${error?.name ?? 'Error'}${Number.isInteger(error?.status) ? ` HTTP ${error.status}` : ''})`);
    return refused('The card could not be fetched, or was already typed in once. Ask to pay again; the person approves it again.');
  }
  if (typeof secret?.site !== 'string' || secret.site.toLowerCase().replace(/\.$/, '') !== site || typeof secret.number !== 'string' || !secret.number)
    return refused('Link gave no card for this payment.');
  // The tab may have moved while Link was answering. Don't send the card
  // to the guest if it already has; the guest checks again before typing.
  if (await check() !== proof) return refused(CHECKOUT_CHANGED);
  const reply = await onScreen(env, '--checkout-fill', { AGENT_PAYMENT_FILL: JSON.stringify({ origin, proof,
    card: { number: secret.number, cvc: secret.cvc ?? '', expMonth: secret.exp_month,
      expYear: secret.exp_year, name: secret.name ?? '', postalCode: secret.postal_code ?? '' } }) }, context);
  secret = undefined;
  const card_ = result?.card ?? 'the card';
  if (!reply) return refused('The checkout could not be verified while filling the card. Check the page; no payment was submitted.');
  if (reply.ok !== true) return refused(`${String(reply.error ?? 'The checkout could not be filled.')} Check the page; no payment was submitted.`);
  return textResult(`Typed ${card_} (${reply.filled.join(', ')}) into the checkout on ${reply.url}, for ${result?.paying ?? 'the approved amount'}. ` +
    'Check the total, then press the page\'s pay button with the desktop tool. The card works once, for that amount.');
}
