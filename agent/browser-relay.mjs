// An agent's own SSH computer whose browser is behind an SSH relay at the
// relay's own address, speaking kali-browser/1 (docs/computers.md, "A browser
// behind a relay"). The relay's forced command hands one AGENT-COMMAND line
// and its JSON to the machine's browser-user spawner (agent/guest/spawner.mjs),
// which runs only its scripts, ready.mjs, visit.mjs and fill.mjs, streams
// their output and ends with an agent/exit line. Every visit and fill asks
// ready.mjs (the relay's own script) first and stops on any doubt; nothing
// is retried.
//
// Rails grants the relay's address for each call (Sidecar::AccessesController).
// The sidecar reaches it from the computer's own keyring with the relay's own
// key, never the computer's: strict host keys against that keyring's
// known_hosts, under the relay's own alias, and no agent, forwarding or prompts.
import { spawn } from 'node:child_process';
import { access } from 'node:fs/promises';
import { constants } from 'node:fs';
import { join } from 'node:path';
import { defineExtension, defineTool } from '@earendil-works/pi-durable';
import { publicUrl, visitWebsite } from './browser.mjs';
import { AGENT_RING, SSH_HOST, SSH_USER, hostKeyAlias, keyringFiles, validPort } from './ssh-computers.mjs';
import { formatError } from './error-code.mjs';

export const CONTRACT = 'kali-browser/1';
const READY = '/opt/agent/ready.mjs';
const VISIT = '/opt/agent/visit.mjs';
const FILL = '/opt/agent/fill.mjs';
const SCREEN_CHECK = 'exact-origin-v1';
// visit.mjs gives up at 40 s; the relay's own way there and back is the rest.
const VISIT_MS = 55_000;
const SCRIPT_MS = 45_000;
const MAX_ANSWER = 16 * 1024 * 1024;

const text = (words, isError = false) => ({ output: [{ type: 'text', text: words }], ...(isError ? { isError } : {}) });
export const RELAY_UNAVAILABLE = 'The browser relay is not available, so nothing was done. Do not try again; tell the person.';
const notReady = why => `The browser behind the relay isn't ready (${why}), so nothing was done. Do not try again; tell the person.`;
const NOT_VISITED = 'Nothing was filled: no page is open in this browser yet. Open the sign-in page with visit_website, then ask again.';

// What Rails granted for this call, the relay's own address, with the
// computer's keyring and SSH user. Each agent's computer names its own relay.
const validTarget = target => !!target && SSH_HOST.test(target.host ?? '') && validPort(target.port) &&
  SSH_USER.test(target.user ?? '') && SSH_USER.test(target.computerUser ?? '') && AGENT_RING.test(target.keyring ?? '');

// The relay's own key, beside the computer's id_ed25519 in its keyring, placed
// there by whoever runs the install (docs/computers.md). The sidecar never
// makes it and never falls back to id_ed25519: without it nothing runs.
const relayIdentity = (dir, keyring) => join(keyringFiles(dir, keyring).folder, 'relay_ed25519');

// The script's output and its exit code from the spawner's closing line, or
// null when the relay could not be reached or did not answer as it should.
function parse(answer) {
  const body = answer.replace(/\n+$/, '');
  const at = body.lastIndexOf('\n');
  let exit;
  try { exit = JSON.parse(body.slice(at + 1)); } catch { return null; }
  if (exit?.jsonrpc !== '2.0' || exit.method !== 'agent/exit') return null;
  return { code: exit.params?.code, output: at < 0 ? '' : body.slice(0, at) };
}

// `ssh`, for tests, is the program run in its place.
export function relayRunner({ dir, ssh = 'ssh' } = {}) {
  return async function run(target, script, args, env, timeoutMs = SCRIPT_MS) {
    if (!dir || !validTarget(target)) return null;
    // The relay's host key, trusted in the computer's keyring under the relay's own address.
    const knownHosts = keyringFiles(dir, target.keyring).knownHostsFile;
    const identity = relayIdentity(dir, target.keyring);
    try { await Promise.all([access(knownHosts, constants.R_OK), access(identity, constants.R_OK)]); } catch { return null; }
    const path = file => `"${file.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"`;
    // No config, no default identity files (an IdentityFile is named), no agent and no HOME,
    // so the computer's id_ed25519, or the sidecar's own, is never offered.
    const child = spawn(ssh, ['-F', '/dev/null', '-T', '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes', '-o', 'IdentityAgent=none',
      '-o', `IdentityFile=${path(identity)}`, '-o', 'ForwardAgent=no', '-o', 'ClearAllForwardings=yes', '-o', 'StrictHostKeyChecking=yes',
      '-o', 'UpdateHostKeys=no', '-o', 'GlobalKnownHostsFile=/dev/null', '-o', `UserKnownHostsFile=${path(knownHosts)}`,
      '-o', `HostKeyAlias=${hostKeyAlias(target.host, target.port)}`, '-o', 'ConnectTimeout=10',
      '-l', target.user, '-p', String(target.port), '--', target.host],
      { stdio: ['pipe', 'pipe', 'ignore'], env: { PATH: process.env.PATH ?? '/usr/bin:/bin' } });
    let answer = '', long = false;
    child.stdout.setEncoding('utf8').on('data', part => {
      if (long || answer.length + part.length > MAX_ANSWER) { long = true; child.kill('SIGKILL'); return; }
      answer += part;
      // The spawner closes with this line; the relay's end then follows.
      if (/"method":"agent\/exit"[^\n]*\}\n$/.test(answer)) child.stdin.end();
    });
    child.stdin.on('error', () => {});
    child.stdin.write(`AGENT-COMMAND\n${JSON.stringify({ command: 'node', args: [script, ...args], env })}\n`);
    const timer = setTimeout(() => child.kill('SIGKILL'), timeoutMs);
    const code = await new Promise(resolve => { child.on('error', () => resolve(null)); child.on('close', resolve); });
    clearTimeout(timer);
    return code === 0 && !long ? parse(answer) : null;
  };
}

// ready.mjs's answer, or why it is not one to act on. The browser must run as
// a user of its own, never the agent's SSH user nor root, so the agent's
// shell can't reach its profile or DevTools. `held` is the spawner's check
// that the DevTools port is listened on by that browser user itself, so no
// page's fields go to a port something else took.
async function readiness(run, target) {
  const ran = await run(target, READY, [], {});
  if (!ran) return notReady('the relay did not answer');
  if (ran.code !== 0) return notReady(`ready.mjs exited ${ran.code}`);
  let said;
  try { said = JSON.parse(ran.output.trim()); } catch { return notReady('ready.mjs said something unreadable'); }
  if (said?.contract !== CONTRACT) return notReady('it speaks another contract');
  if (typeof said.user !== 'string' || !said.user || said.user === target.computerUser) return notReady('its browser runs as the agent\'s own user');
  if (!Number.isInteger(said.uid) || said.uid === 0) return notReady('its browser runs as root');
  if (said.devtools?.held !== true) return notReady('its DevTools port is not held by the browser\'s own user');
  return null;
}

const httpsOrigin = address => {
  try {
    const url = new URL(address);
    return url.protocol === 'https:' && !url.username && !url.password ? url.origin : null;
  } catch { return null; }
};

// targetFor(api, context) is what Rails grants the conversation now, or null.
export function browserRelay(targetFor, { run, log = line => console.error(line) }) {
  // The page each conversation last opened here, which fill.mjs fills.
  const visited = new Map();
  const target = (api, context) => targetFor(api, context).catch(error => {
    log(`sidecar: browser relay target lookup failed: ${formatError(error)}`);
    return null;
  });

  const visit = defineTool({
    ...visitWebsite,
    description: 'Open a public web page in your browser, where your logins apply. Returns the page title, the text on the page and a screenshot you can look at.',
    async execute(args, api, context) {
      const url = publicUrl(args.url);
      const relay = await target(api, context);
      if (!validTarget(relay)) return text(RELAY_UNAVAILABLE, true);
      const refusal = await readiness(run, relay);
      if (refusal) return text(refusal, true);
      const ran = await run(relay, VISIT, [url], {}, VISIT_MS);
      if (!ran) throw new Error(`The browser could not open ${url} (the relay did not answer)`);
      if (ran.code !== 0) throw new Error(`The browser could not open ${url} (exit ${ran.code})`);
      const { title, text: words, screenshot } = JSON.parse(ran.output);
      visited.set(String(api.conversationId), url);
      return { output: [
        { type: 'text', text: `Visited ${url}\nTitle: ${title || '(none)'}\n\n${words || '(no text found on the page)'}` },
        { type: 'image', data: screenshot, mimeType: 'image/jpeg' }
      ] };
    }
  });

  // Before Rails is asked at all, so a browser that isn't ready, or a page
  // that isn't https, reads nothing from the vault. Null when it may go on.
  async function precheck(args, api, context) {
    if ((args?.step ?? 'sign_in') !== 'sign_in') return 'Security questions are not answered in this browser: ask the person for the answer.';
    if (Object.hasOwn(args ?? {}, 'password_fields')) return 'Named password boxes are not filled in this browser: ask the person to fill them.';
    const relay = await target(api, context);
    if (!validTarget(relay)) return RELAY_UNAVAILABLE;
    const refusal = await readiness(run, relay);
    if (refusal) return refusal;
    const page = visited.get(String(api.conversationId));
    if (!page) return NOT_VISITED;
    if (!httpsOrigin(page)) return `Nothing was filled: the page open, ${new URL(page).origin}, is not https.`;
    return null;
  }

  // After the person approved: ready again, the page on the approved site,
  // then the password, once, to fill.mjs alone (5ecf3b0c's AGENT_SIGN_IN).
  async function fill(signIn, call, result, api, context) {
    if (typeof signIn !== 'function') return text('Saved sign-ins are not set up here.', true);
    const relay = await target(api, context);
    if (!validTarget(relay)) return text(RELAY_UNAVAILABLE, true);
    const refusal = await readiness(run, relay);
    if (refusal) return text(refusal, true);
    const page = httpsOrigin(visited.get(String(api.conversationId)) ?? '');
    const sites = Array.isArray(result?.sites) ? result.sites.map(site => httpsOrigin(String(site))).filter(Boolean) : [];
    if (result?.screenCheck !== SCREEN_CHECK || !page || !sites.includes(page))
      return text('Nothing was filled: the page open is not on the saved sign-in\'s site. Open its sign-in page with visit_website, then ask again.', true);

    let secret;
    try {
      secret = await signIn({ actorId: call.actorId, workspaceId: call.workspaceId, conversationId: call.conversationId,
        taskId: call.taskId, callId: call.callId, screenCheck: SCREEN_CHECK }, context.abortSignal);
    } catch (error) {
      log(`sidecar: browser relay sign-in redeem failed: ${formatError(error)}`);
      secret = null;
    }
    if (!Array.isArray(secret?.sites) || JSON.stringify(secret.sites) !== JSON.stringify(result.sites))
      return text('The saved sign-in could not be fetched, was already used, or its site changed. Ask to use it again.', true);
    if (typeof secret.password !== 'string' || !secret.password) return text('The saved sign-in has no password in the password manager.', true);

    const given = { host: new URL(page).hostname, username: secret.username ?? '', password: secret.password,
      ...(secret.account ? { account: secret.account } : {}) };
    const ran = await run(relay, FILL, [], { AGENT_SIGN_IN: JSON.stringify(given) });
    let reply;
    try { reply = ran && JSON.parse(ran.output.trim().split('\n').at(-1)); } catch (error) {
      log(`sidecar: browser relay fill reply parse failed: ${formatError(error)}`);
      reply = null;
    }
    if (!reply) return text('The browser did not answer, so it may not be filled. Open the sign-in page with visit_website, then ask again.', true);
    if (reply.ok !== true || !Array.isArray(reply.filled)) return text(String(reply.error ?? 'The page could not be filled.'), true);
    return text(`Filled the ${reply.filled.join(' and ')} for ${result.signIn ?? 'the saved sign-in'} on ${reply.url}. ` +
      'Nothing was sent: this browser has no tool to press the page\'s button, so tell the person it is filled.');
  }

  return { visit, precheck, fill, extension: defineExtension({ name: 'omakase.browser-relay', tools: [visit] }) };
}
