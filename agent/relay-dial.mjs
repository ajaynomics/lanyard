// Reaching a Sprite's relay (agent/sprite-relay.mjs) for sprites-bridge.mjs:
// at its private address, or through the platform's connect. Its own module
// so the tests can drive the dial's timing with fake timers.
import { randomBytes } from 'node:crypto';
import { request as httpRequest } from 'node:http';
import { request as httpsRequest } from 'node:https';
import { connect } from 'node:net';

// A relay that takes no connection in time: its address answered nothing, or
// refused until open's deadline. Said on one line, never with the key.
export class RelayUnreachable extends Error { name = 'RelayUnreachable'; }
// A running Sprite's relay takes a connection in milliseconds; one that has
// not in this long never will (#764: a dropped one waits 127 s on the kernel).
export const DIAL_MS = 5000;
// How long open keeps trying a relay that refuses, and how often.
export const OPEN_MS = 30000;
export const RETRY_MS = 500;

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

// A socket to the Sprite's relay: at its private address, or, given
// `platform` ({ base, token }), through the platform's connect, which
// upgrades as a websocket would (so a proxy in front passes it) and then
// carries raw bytes. Either within `ms`.
export function dial({ ip, port }, ms, { name, platform } = {}) {
  const late = () => new RelayUnreachable(`${name}'s relay took no connection in ${ms} ms`);
  // Keep an error listener across the await boundary until the caller attaches its own (#1056).
  const guardSocket = socket => socket.on('error', error => { if (socket.listenerCount('error') === 1) socket.earlyError = error; });
  if (!platform) return new Promise((resolve, reject) => {
    const failed = error => { clearTimeout(timer); reject(error); };
    const socket = connect({ host: ip, port }, () => { clearTimeout(timer); socket.off('error', failed); guardSocket(socket); resolve(socket); });
    const timer = setTimeout(() => socket.destroy(late()), ms);
    socket.once('error', failed);
  });
  return new Promise((resolve, reject) => {
    const url = `${platform.base}/v2/sprites/${encodeURIComponent(name)}/connect`;
    const request = (url.startsWith('https:') ? httpsRequest : httpRequest)(url, { headers: {
      Authorization: `Bearer ${platform.token}`, Connection: 'Upgrade', Upgrade: 'websocket',
      'Sec-WebSocket-Version': '13', 'Sec-WebSocket-Key': randomBytes(16).toString('base64') } });
    const timer = setTimeout(() => request.destroy(late()), ms);
    request.on('upgrade', (response, socket, head) => {
      clearTimeout(timer);
      guardSocket(socket);
      if (head.length) socket.unshift(head);
      resolve(socket);
    });
    request.on('response', response => {
      clearTimeout(timer);
      response.resume();
      reject(new Error(`connecting through the platform failed (${response.statusCode})`));
    });
    request.on('error', error => { clearTimeout(timer); reject(error); });
    request.end();
  });
}

// The relay may still be binding its port just after the entrypoint starts,
// so a refusal is tried again until the deadline, which each try ends by too.
// One that answers nothing is not: no relay is binding there. `readdress`,
// when given, looks the address up again before each retry.
export async function open(address, { name, platform, readdress, dialMs = DIAL_MS, openMs = OPEN_MS, retryMs = RETRY_MS } = {}) {
  let { ip, port } = address;
  const deadline = Date.now() + openMs;
  for (;;) {
    try {
      return await dial({ ip, port }, Math.max(0, Math.min(dialMs, deadline - Date.now())), { name, platform });
    } catch (error) {
      if (error instanceof RelayUnreachable) throw error;
      if (Date.now() > deadline) throw new RelayUnreachable(`${name}'s relay refused connections for ${openMs / 1000} s (${error.code ?? error.message})`);
      await sleep(retryMs);
      if (readdress) ({ ip, port } = await readdress());
    }
  }
}
