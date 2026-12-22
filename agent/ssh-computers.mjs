// An agent's computer as a folder on a real machine, reached over SSH: the
// agent works there as one Unix user, as a person does in a terminal. Nothing
// isolates it from what that user can reach, which is the point and the risk
// (docs/computers.md): Rails offers it only where the install lists it, and
// the person turns it on for one agent at a time.
//
// pi-env does the SSH (agent/node_modules/@earendil-works/pi-env): strict
// host keys against our own known-hosts file, no forwarding, no prompts, and
// its daemon put on the machine and checked by its hash before every start.
// Each agent has its own key pair, made on first use, and its own list of
// trusted hosts, in a folder of its own (its keyring, `agent-<id>`, named by
// Rails). One agent's key and trust never open a machine to another agent:
// pointed at jordan@homeserver, the person's other agent offers its own key,
// which nobody added there. Computers made before keys were per agent keep
// their person's keyring (`person-<id>`), and `shared` is the install's
// original single key pair, kept for the one person who used SSH computers
// before keys were per person.
import { join, posix } from 'node:path';
import { spawn } from 'node:child_process';
import { mkdir, readFile, access, stat } from 'node:fs/promises';
import { constants } from 'node:fs';
import { PassThrough, Writable } from 'node:stream';
import { RemoteExecutionEnv, sshConnection, scanHostKey, acceptHostKey, HostKeyChangedError, openProcess } from '@earendil-works/pi-env';
import { exitLine, STDERR_CHARS } from './command-connectors.mjs';

// A host name or IPv4 address, a Unix user name, and an absolute folder with
// no `..`; what Rails validates (Computer) and the sidecar checks again.
export const SSH_HOST = /^[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$/i;
export const SSH_USER = /^[a-z_][a-z0-9_-]{0,31}$/;
export const validFolder = folder => typeof folder === 'string' && folder.length <= 1024 && folder.startsWith('/') &&
  !/[\0\n\r]/.test(folder) && !folder.split('/').includes('..');
export const KEYRING = /^(?:shared|(?:agent|person)-[1-9][0-9]{0,17})$/;
const CONFIGURED_RING = /^configured-[a-z0-9][a-z0-9-]{0,47}$/;
const CONFIGURED_FOLDER = /^(?:\/[a-zA-Z0-9_-][a-zA-Z0-9._-]*)+$/;
export const validPort = port => Number.isInteger(port) && port >= 1 && port <= 65535;
const portSuffix = port => port === undefined || port === 22 ? '' : `:${port}`;
// What a host's key is trusted under in a keyring's known_hosts: its name, and its port unless 22.
export const hostKeyAlias = (host, port) => `pi-env-${host}${portSuffix(port)}`;
export const validSsh = ({ host, user, folder, keyring, port }) =>
  typeof host === 'string' && SSH_HOST.test(host) && typeof user === 'string' && SSH_USER.test(user) && validFolder(folder) &&
  typeof keyring === 'string' && (KEYRING.test(keyring) && (port === undefined || validPort(port)) ||
    CONFIGURED_RING.test(keyring) && port === undefined && CONFIGURED_FOLDER.test(folder));
export const isConfiguredSsh = computer => computer?.provider === 'ssh' && CONFIGURED_RING.test(computer.keyring ?? '');

export const AGENT_RING = /^agent-[1-9][0-9]{0,17}$/;
export const validAgentSsh = where => !!where && validSsh(where) && AGENT_RING.test(where.keyring);
export const validSshScreen = value => !!value && typeof value === 'object' && Object.keys(value).sort().join(',') === 'display,port' &&
  typeof value.display === 'string' && /^:[0-9]{1,3}$/.test(value.display) && validPort(value.port);
export const SSH_BROWSER_UNAVAILABLE = "This machine's browser-user launcher isn't set up.";

const run = (program, args) => new Promise((resolve, reject) => {
  const child = spawn(program, args, { stdio: ['ignore', 'pipe', 'pipe'] });
  let out = '', err = '';
  child.stdout.setEncoding('utf8').on('data', text => { out += text; });
  child.stderr.setEncoding('utf8').on('data', text => { err = (err + text).slice(-2000); });
  child.on('error', reject);
  child.on('close', code => code === 0 ? resolve(out) : reject(new Error(err.trim() || `${program} exited ${code}`)));
});

// A command connector's process (command-connectors.mjs) on the machine, from
// the agent's env: pi-env's daemon starts it with plain pipes over the agent's
// own connection, so nothing more is let in than its shell already has. It
// gets the user's environment, as the agent's shell does, plus the entry's.
// A leading ~/ and a relative cwd name the agent's folder, as they name a
// Sprite's home. The daemon runs argv without a shell, so nothing is quoted.
export async function sshCommand(env, spec) {
  const homed = value => value.replace(/^~\//, `${env.cwd}/`);
  const stdout = new PassThrough();
  let stderr = '';
  const child = await openProcess(env.connection, { cwd: posix.resolve(env.cwd, homed(spec.cwd ?? '.')),
    argv: [homed(spec.command), ...spec.args.map(homed)], env: spec.env,
    onStdout: bytes => stdout.write(bytes),
    onStderr: bytes => { stderr = (stderr + Buffer.from(bytes).toString('utf8')).slice(-STDERR_CHARS * 4); } });
  child.exited.then(code => stdout.end(exitLine(code, stderr)), error => stdout.end(exitLine(null, `${stderr}${error.message}`)));
  const stdin = new Writable({ write(chunk, _, done) { child.write(chunk); done(); }, final(done) { child.closeStdin(); done(); } });
  return { stdin, stdout, kill: () => child.close() };
}

// A keyring's folder, its key and its trusted hosts, under the sidecar's SSH folder.
export function keyringFiles(dir, keyring) {
  if (typeof keyring !== 'string' || !KEYRING.test(keyring)) throw new Error('invalid_computer');
  const folder = keyring === 'shared' ? dir : join(dir, keyring.startsWith('agent-') ? 'agents' : 'people', keyring);
  return { folder, identityFile: join(folder, 'id_ed25519'), knownHostsFile: join(folder, 'known_hosts') };
}

// `ssh`, for tests, is the program pi-env runs in its place.
export function sshComputers({ dir, ssh, onLog } = {}) {
  if (!dir) throw new Error('ssh_dir_required');
  const logError = onLog ?? (line => console.error(line));
  const ring = keyring => keyringFiles(dir, keyring);
  const target = ({ host, user, keyring, port }, { identityFile, knownHostsFile } = ring(keyring)) => {
    if (typeof host !== 'string' || !SSH_HOST.test(host) || typeof user !== 'string' || !SSH_USER.test(user) ||
        port !== undefined && !validPort(port)) throw new Error('invalid_computer');
    return { host, user, identityFile, knownHostsFile, hostKeyAlias: hostKeyAlias(host, port),
      ...(KEYRING.test(keyring) ? { port: port ?? 22 } : {}), ...(ssh ? { ssh } : {}) };
  };
  const made = new Map();
  const ensureKey = keyring => {
    const { folder, identityFile } = ring(keyring);
    if (!made.has(keyring)) made.set(keyring, (async () => {
      await mkdir(folder, { recursive: true, mode: 0o700 });
      try { await access(identityFile); } catch (error) {
        if (error.code !== 'ENOENT') {
          logError(`ssh ${keyring} identity check failed: ${error.message}\n`);
          throw error;
        }
        await run('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-C', 'durable-assistants', '-f', identityFile]);
      }
    })().catch(error => { made.delete(keyring); throw error; }));
    return made.get(keyring);
  };
  const connections = new Map();

  return {
    // The keyring's public half, for the person to add to the user's authorized_keys.
    async publicKey(keyring) {
      await ensureKey(keyring);
      return (await readFile(`${ring(keyring).identityFile}.pub`, 'utf8')).trim();
    },
    // Whether the host's key is trusted, with its fingerprints: the trusted
    // ones, or what the host presents now, for the person to compare with
    // ones they got another way before trusting it.
    async hostKey(where) {
      const at = target(where);
      let trusted = '';
      try {
        const info = await stat(at.knownHostsFile);
        if (!info.isFile()) throw Object.assign(new Error('known_hosts is not a regular file'), { code: 'EISDIR' });
        trusted = await run('ssh-keygen', ['-l', '-F', at.hostKeyAlias, '-f', at.knownHostsFile]);
      } catch (error) {
        if (error.code !== 'ENOENT' && error.message !== 'ssh-keygen exited 1') {
          logError(`ssh ${where.keyring} hostKey lookup failed (${at.hostKeyAlias}): ${error.message}\n`);
          throw error;
        }
      }
      const fingerprints = trusted.split('\n').filter(line => line.trim() && !line.startsWith('#'))
        .map(line => line.trim().split(/\s+/).find(part => part.startsWith('SHA256:'))).filter(Boolean);
      if (fingerprints.length) return { trusted: true, fingerprints };
      return { trusted: false, fingerprints: (await scanHostKey(at)).fingerprints.map(line => line.split(/\s+/)[1]) };
    },
    // Trusts the host's key only if it is still the one the person saw. A
    // key that changed from a trusted one is never replaced here.
    async trust(where, seen) {
      const at = target(where);
      const { lines, fingerprints } = await scanHostKey(at);
      const now = fingerprints.map(line => line.split(/\s+/)[1]).sort();
      if (!Array.isArray(seen) || JSON.stringify([...seen].sort()) !== JSON.stringify(now)) throw new Error('host_key_changed');
      await mkdir(ring(where.keyring).folder, { recursive: true, mode: 0o700 });
      try { await acceptHostKey(at, lines); } catch (error) {
        throw error instanceof HostKeyChangedError ? new Error('host_key_changed') : error;
      }
      return { trusted: true, fingerprints: now };
    },
    // Not the shell connection. No command, listener, or destination supplied by the client.
    async screen(where, screenPort) {
      if (!validAgentSsh(where) || !validPort(screenPort)) throw new Error('invalid_computer');
      const at = target(where);
      await Promise.all([access(at.identityFile, constants.R_OK), access(at.knownHostsFile, constants.R_OK)]);
      const path = file => `"${file.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"`;
      const pipe = spawn(at.ssh ?? 'ssh', ['-F', '/dev/null', '-T', '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes',
        '-o', 'IdentityAgent=none', '-o', 'StrictHostKeyChecking=yes', '-o', 'UpdateHostKeys=no',
        '-o', 'GlobalKnownHostsFile=/dev/null', '-o', `UserKnownHostsFile=${path(at.knownHostsFile)}`,
        '-o', `HostKeyAlias=${at.hostKeyAlias}`, '-o', `IdentityFile=${path(at.identityFile)}`,
        '-o', 'ConnectTimeout=10', '-l', at.user, '-p', String(at.port), '-W', `127.0.0.1:${screenPort}`, '--', at.host],
        { stdio: ['pipe', 'pipe', 'ignore'] });
      await new Promise((resolve, reject) => { pipe.once('spawn', resolve); pipe.on('error', reject); });
      return pipe;
    },
    // The agent works in its folder. One connection per keyring, user and
    // endpoint. A configured keyring belongs to the install, so it never goes
    // through publicKey, hostKey or trust, and missing files are not made.
    async env(where) {
      if (!validSsh(where)) throw new Error('invalid_computer');
      const { host, user, folder, keyring } = where;
      let at;
      if (CONFIGURED_RING.test(keyring)) {
        const dirPath = join(dir, 'configured', keyring);
        at = { ...target(where, { identityFile: join(dirPath, 'id_ed25519'), knownHostsFile: join(dirPath, 'known_hosts') }), configFile: '/dev/null' };
        try { await Promise.all([access(at.identityFile, constants.R_OK), access(at.knownHostsFile, constants.R_OK)]); }
        catch { throw new Error('configured_ssh_unavailable'); }
      } else {
        at = target(where);
        await ensureKey(keyring);
      }
      const id = `${keyring}:${user}@${host}${portSuffix(at.port)}`;
      if (!connections.has(id)) connections.set(id, sshConnection({ ...at, onLog }).connection);
      return new RemoteExecutionEnv({ connection: connections.get(id), id: `ssh:${id}`, cwd: folder });
    },
    close() { for (const connection of connections.values()) connection.close(); connections.clear(); }
  };
}
