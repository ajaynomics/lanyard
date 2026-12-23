// A stand-in for boxd's gRPC API on loopback (BoxdApi, the service
// @boxd-sh/sdk calls), for the calls agent/boxd-bridge.mjs makes. No
// platform, network or cost.
//
// - Every call needs the bearer token; a wrong one is UNAUTHENTICATED, which
//   the SDK never retries. `echoRefused`: the refusal quotes the credential it
//   was given, as a careless server might.
// - A machine is `running`, `suspended`, `hibernated` or `stopped`. resume only
//   from suspended, wake only from hibernated, start only from stopped;
//   anything else is FAILED_PRECONDITION.
// - Its disk is a private directory here, kept through every sleep and
//   deleted with the machine.
// - exec runs only on a running machine, and really runs: `/bin/sh -c` in the
//   machine's directory (its HOME), piped both ways, with the real exit code.
// - setAutoSuspendTimeout is kept on the machine (autoSuspendTimeoutSecs), in any state.
// - idleIgnoreOutbound, asked at create or by setIdleIgnoreOutbound, is kept on the machine;
//   unset when never asked, as boxd's org default then decides.
// - streams() counts the exec calls still open, a pi-env daemon's included.
// - setProxyAuth sets the default route's sign-in (defaultRouteAuth); the org default is off.
// - Sizes are 1 vCPU/4G, 2/8G, 4/16G and 8/32G; none named is the largest
//   under `maxVcpu`, as boxd's org default is.
//
// `browserEnv`: each machine runs the real agent/guest/spawner.mjs as its
// screen's script-only spawner, as the image does, with `browserArgs`
// (--cdp-port), on the socket spawnSocketOf(name) names, which a test tells
// the bridge (boxd-bridge.mjs --spawn-socket). `machineEnv`: more of its exec environment.
import { createRequire } from 'node:module';
import { spawn } from 'node:child_process';
import { mkdir, rm } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { tmpdir } from 'node:os';
import { randomBytes } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { Server, ServerCredentials, status } from '@grpc/grpc-js';
import { privateDir } from './processes.mjs';

// The service the SDK itself is generated from, so the stand-in answers its exact messages.
const SDK = dirname(createRequire(import.meta.url).resolve('@boxd-sh/sdk'));
const generated = await import(join(SDK, '_generated', 'api.js'));
const message = (method, value, responseName = `${method[0].toUpperCase()}${method.slice(1)}Response`) =>
  generated[responseName].fromPartial(value);

const SPAWNER = join(dirname(fileURLToPath(import.meta.url)), '..', 'guest', 'spawner.mjs');
// CI runs the tests as root, which the spawner refuses on a machine.
const AS_ROOT = process.getuid?.() === 0 ? ['--allow-root'] : [];
const PATH = [...new Set([dirname(process.execPath), '/usr/bin', '/bin'])].join(':');
const GIB = 1024 ** 3;
const SIZES = [[1, 4 * GIB], [2, 8 * GIB], [4, 16 * GIB], [8, 32 * GIB]];

export async function boxdStandIn({ token = 'made-up-token', image = 'registry.example/acme/agent:test', root, maxVcpu = 4, browserEnv, browserArgs = [], machineEnv = {}, echoRefused = false, signInUnsupported = false, ignoreIsolated = false, omitIsolated = false, ignoreSshOff = false, omitSshDisabled = false, proxyAuthDefault = true, defaultProxyPublic = false, defaultProxyMissing = false, region = 'fra', regions } = {}) {
  root ??= await privateDir('boxd-');
  const machines = new Map(), snapshots = new Map(), log = [];
  let openStreams = 0, port = 0;
  // A Unix socket's path is short (108 bytes), so in the temp directory itself.
  const sockets = `boxd-browser-${randomBytes(6).toString('hex')}`;
  const spawnSocketOf = name => join(tmpdir(), `${sockets}-${name}.sock`);
  const authorized = call => call.metadata.get('authorization')[0] === `Bearer ${token}`;
  const refusal = call => echoRefused ? `bad token ${call.metadata.get('authorization')[0]}` : 'bad token';
  const refused = (code, details) => Object.assign(new Error(details), { code, details });
  const missing = () => refused(status.NOT_FOUND, 'vm not found');
  const unary = (name, handle, responseName) => async (call, reply) => {
    const vm = call.request.vmId ?? call.request.vm ?? call.request.name;
    log.push(`${name} ${vm ?? ''}`.trim());
    if (!authorized(call)) return reply({ code: status.UNAUTHENTICATED, details: refusal(call) });
    try { reply(null, message(name, await handle(call.request, machines.get(vm)), responseName)); } catch (error) { reply(error); }
  };
  const info = machine => ({ vmId: machine.id ?? machine.name, name: machine.name, imageRef: machine.image, status: machine.status,
    vcpu: machine.vcpu, memoryBytes: machine.memoryBytes, diskBytes: machine.diskBytes, bootTimeMs: machine.bootTimeMs ?? 0,
    ...(omitIsolated ? {} : { isolated: machine.isolated === true }),
    ...(omitSshDisabled ? {} : { sshDisabled: machine.sshDisabled === true }),
    networks: machine.networks ?? [],
    region: machine.region ?? region });
  const size = ({ vcpu = 0 } = {}) => (vcpu ? SIZES.find(([v]) => v === vcpu) : SIZES.findLast(([v]) => v <= maxVcpu)) ??
    (() => { throw refused(status.INVALID_ARGUMENT, `no size has ${vcpu} vCPU`); })();

  // Each process a machine runs leads its own group, so a sleep pauses or ends all it started.
  const signal = (machine, name) => { for (const child of machine.processes) try { process.kill(-child.pid, name); } catch {} };
  const firstStarts = new Map(), destroyRefused = new Set(), destroyLinger = new Map(), proxyAuthRefused = new Set();
  const createLookupRefused = new Set(), dropIsolatedOnBoot = new Set(), onReboot = new Map();
  async function boot(machine) {
    machine.status = 'running';
    machine.bootTimeMs = 1500;
    if (dropIsolatedOnBoot.has(machine.name)) machine.isolated = false;
    if (!browserEnv) return;
    machine.socket = spawnSocketOf(machine.name);
    const spawner = spawn(process.execPath, [SPAWNER, ...AS_ROOT, ...browserArgs], { detached: true, stdio: ['ignore', 'pipe', 'inherit'],
      env: { PATH, HOME: machine.dir, USER: 'browser', ...browserEnv, SPRITE_SPAWN_SOCKET: machine.socket } });
    machine.processes.add(spawner);
    spawner.on('exit', () => machine.processes.delete(spawner));
    await new Promise((resolve, reject) => {
      let out = '';
      spawner.stdout.on('data', data => { out += data; if (/spawner listening/.test(out)) resolve(); });
      spawner.on('exit', () => reject(new Error('the spawner never listened')));
    });
  }
  // Suspended and hibernated keep their memory, so what runs is paused; stopped is a cold boot after.
  async function sleep(machine, state) {
    machine.status = state;
    if (state !== 'stopped') return signal(machine, 'SIGSTOP');
    signal(machine, 'SIGKILL');
    if (machine.socket) await rm(machine.socket, { force: true });
    machine.socket = undefined;
  }
  const resume = machine => { machine.status = 'running'; signal(machine, 'SIGCONT'); };
  const from = (machine, state, action) => {
    if (!machine) throw missing();
    if (machine.status !== state) throw refused(status.FAILED_PRECONDITION, `cannot ${action} a machine that is ${machine.status}`);
  };
  const put = async (name, state) => { const machine = machines.get(name); from(machine, 'running', state); await sleep(machine, state); };

  const server = new Server();
  server.addService(generated.BoxdApiService, new Proxy({
    whoami: unary('whoami', () => ({ userId: 'usr_test' })),
    getOrgProxyAuthDefault: unary('getOrgProxyAuthDefault', () => (proxyAuthDefault == null ? {} : { enabled: proxyAuthDefault === true })),
    listRegions: unary('listRegions', () => ({
      regions: (typeof regions === 'function' ? regions(`http://127.0.0.1:${port}`) : regions) ??
        [{ id: region, name: region === 'fra' ? 'Frankfurt' : region, zone: region === 'fra' ? 'boxd.sh' : `${region}.boxd.sh`,
          apiEndpoint: `http://127.0.0.1:${port}`, home: true, orgState: 'enabled' }],
      orgId: 'org_test',
      thisRegion: region
    })),
    getVm: unary('getVm', async (_, machine) => {
      if (!machine) throw missing();
      // `lookups`: how many it answers before it is refused, or (`vanish`) found missing.
      if (machine.lookups !== undefined && machine.lookups-- <= 0) throw machine.vanish ? missing() : refused(status.PERMISSION_DENIED, 'lookups refused');
      if (machine.lingerPolls !== undefined) {
        if (machine.lingerPolls-- <= 0) {
          machines.delete(machine.name);
          await rm(machine.dir, { recursive: true, force: true });
          throw missing();
        }
        return info(machine);
      }
      if (machine.status === 'pending' && --machine.pendingPolls <= 0) await boot(machine);
      return info(machine);
    }),
    getSnapshot: unary('getSnapshot', async request => {
      const snap = snapshots.get(request.name);
      if (!snap) throw refused(status.NOT_FOUND, `snapshot not found: ${request.name}`);
      if (snap.getDelayMs) await new Promise(resolve => setTimeout(resolve, snap.getDelayMs));
      if (snap.getError) throw refused(status.UNAVAILABLE, snap.getError);
      return {
        snapshot: {
          snapshotId: snap.id ?? `snap_${request.name}`,
          name: request.name,
          version: snap.version ?? 1,
          status: snap.status ?? 'ready',
          sizeBytes: snap.sizeBytes ?? 1024,
          vcpu: snap.vcpu ?? 1,
          memoryBytes: Number(snap.memoryBytes ?? 4 * GIB),
          createdAt: 1700000000000,
          updatedAt: 1700000000000,
          storage: snap.storage ?? 'local',
          archived: snap.archived ?? false,
          region: snap.region ?? region,
          os: snap.os ?? 'linux'
        }
      };
    }),
    createVmFromSnapshot: unary('createVmFromSnapshot', async request => {
      if (machines.has(request.name)) throw refused(status.ALREADY_EXISTS, `${request.name} exists`);
      const snap = snapshots.get(request.snapshot);
      if (!snap) throw refused(status.NOT_FOUND, `snapshot not found: ${request.snapshot}`);
      if (request.config?.vcpu || request.config?.memoryBytes || request.config?.diskBytes) {
        throw refused(status.INVALID_ARGUMENT, 'cannot specify machine size when creating from a snapshot');
      }
      const machine = {
        name: request.name,
        image: snap.image ?? image,
        vcpu: snap.vcpu ?? 1,
        memoryBytes: Number(snap.memoryBytes ?? 4 * GIB),
        diskBytes: 0,
        env: {},
        idleIgnoreOutbound: request.config?.idleIgnoreOutbound,
        isolated: ignoreIsolated ? false : Boolean(request.isolated),
        sshDisabled: ignoreSshOff ? false : request.config?.network?.ssh === false,
        networks: [],
        region,
        fromSnapshot: request.snapshot,
        ...(createLookupRefused.has(request.name) ? { lookups: 0 } : {}),
        created: request,
        dir: join(root, request.name),
        processes: new Set()
      };
      await mkdir(machine.dir, { recursive: true });
      if (snap.onCreate) await snap.onCreate(machine);
      machines.set(machine.name, machine);
      if (firstStarts.has(machine.name)) Object.assign(machine, { status: 'pending', pendingPolls: firstStarts.get(machine.name) });
      else await boot(machine);
      return { vmId: machine.name, name: machine.name, image: machine.image, status: machine.status };
    }, 'CreateVmResponse'),
    rebootVm: unary('rebootVm', async (_, machine) => {
      if (!machine) throw missing();
      const hook = onReboot.get(machine.name);
      if (hook) await hook(machine);
      return {};
    }),
    createVm: unary('createVm', async request => {
      if (machines.has(request.name)) throw refused(status.ALREADY_EXISTS, `${request.name} exists`);
      for (const proxy of request.config?.network?.proxies ?? []) {
        if (!(proxy.name ?? '')) {
          throw refused(status.FAILED_PRECONDITION, 'subdomain name cannot be empty');
        }
        if (!/^[a-z0-9-]+$/.test(proxy.name)) {
          throw refused(status.FAILED_PRECONDITION, 'subdomain name must contain only lowercase letters, numbers, and hyphens');
        }
      }
      const [vcpu, memoryBytes] = size(request.config);
      const machine = { name: request.name, image: request.imageRef || image, vcpu, memoryBytes, diskBytes: request.config?.diskBytes || 0,
        env: Object.fromEntries((request.env ?? []).map(({ key, value }) => [key, value])),
        idleIgnoreOutbound: request.config?.idleIgnoreOutbound,
        isolated: ignoreIsolated ? false : Boolean(request.isolated),
        sshDisabled: ignoreSshOff ? false : request.config?.network?.ssh === false,
        networks: request.networks ?? [],
        region,
        ...(createLookupRefused.has(request.name) ? { lookups: 0 } : {}),
        created: request, dir: join(root, request.name), processes: new Set() };
      await mkdir(machine.dir, { recursive: true });
      machines.set(machine.name, machine);
      if (firstStarts.has(machine.name)) Object.assign(machine, { status: 'pending', pendingPolls: firstStarts.get(machine.name) }); else await boot(machine);
      return { vmId: machine.name, name: machine.name, image: machine.image, status: machine.status };
    }),
    startVm: unary('startVm', async (_, machine) => { from(machine, 'stopped', 'start'); await boot(machine); return {}; }),
    // Any state: the idle timer is boxd's own setting on the machine, kept through every sleep.
    setAutoSuspendTimeout: unary('setAutoSuspendTimeout', (request, machine) => {
      if (!machine) throw missing();
      machine.autoSuspendTimeoutSecs = request.timeoutSecs;
      return {};
    }),
    setIdleIgnoreOutbound: unary('setIdleIgnoreOutbound', (request, machine) => {
      if (!machine) throw missing();
      machine.idleIgnoreOutbound = request.enabled;
      return {};
    }),
    // The default route's sign-in ("" or "@" names it); the org default here is off, as boxd's was.
    // `signInUnsupported`: a cluster that takes the setting but answers without sign-in.
    setProxyAuth: unary('setProxyAuth', (request, machine) => {
      if (!machine) throw missing();
      if (!['', '@', machine.name].includes(request.name)) throw refused(status.NOT_FOUND, `no route ${request.name}`);
      if (proxyAuthRefused.has(machine.name)) throw refused(status.UNAVAILABLE, 'boxd could not set the sign-in just now');
      if (request.auth) Object.assign(machine, { defaultRouteAuth: request.auth, routeAuthSetWhile: machine.status });
      const auth = !signInUnsupported && machine.defaultRouteAuth === 'on';
      return { auth, authSetting: machine.defaultRouteAuth ?? 'inherit', authSource: machine.defaultRouteAuth && machine.defaultRouteAuth !== 'inherit' ? 'proxy' : 'org', authPreflight: false };
    }),
    listProxies: unary('listProxies', (_, machine) => {
      if (!machine) throw missing();
      if (defaultProxyMissing) return { proxies: [] };
      const authSetting = signInUnsupported ? 'inherit' : (machine.defaultRouteAuth ?? 'inherit');
      const auth = !signInUnsupported && !defaultProxyPublic && (authSetting === 'on' || (authSetting === 'inherit' && proxyAuthDefault === true));
      return { proxies: [{ name: '', vmId: machine.id ?? machine.name, vmName: machine.name, domain: `${machine.name}.boxd.sh`,
        effectivePort: 8000, portMode: 'auto', isDefault: true, auth, authSetting,
        authSource: authSetting !== 'inherit' ? 'proxy' : 'org', authPreflight: false }] };
    }),
    wakeVm: unary('wakeVm', (_, machine) => { from(machine, 'hibernated', 'wake'); resume(machine); return {}; }),
    resumeVm: unary('resumeVm', (_, machine) => { from(machine, 'suspended', 'resume'); resume(machine); return { resumeUs: 840 }; }),
    destroyVm: unary('destroyVm', async (_, machine) => {
      if (!machine) throw missing();
      if (destroyRefused.has(machine.name)) throw refused(status.UNAVAILABLE, 'boxd could not delete it just now');
      signal(machine, 'SIGKILL');
      if (machine.socket) await rm(machine.socket, { force: true });
      const linger = destroyLinger.get(machine.name);
      if (linger) {
        if (Number.isFinite(linger)) destroyLinger.delete(machine.name);
        machine.lingerPolls = linger;
        machine.status = 'destroying';
        return {};
      }
      machines.delete(machine.name);
      await rm(machine.dir, { recursive: true, force: true });
      return {};
    }),
    // The SDK's exec and streamExec: a first chunk with the command, then stdin
    // chunks and a half-close; back come output chunks, then one with the exit code.
    exec: call => {
      let child, open = false;
      const closed = () => { if (open) { open = false; openStreams--; } };
      call.on('data', chunk => {
        if (child) return void (chunk.stdin && chunk.data.length && child.stdin.write(chunk.data));
        log.push(`exec ${chunk.vmId} ${chunk.command}`);
        if (!authorized(call)) return void call.emit('error', { code: status.UNAUTHENTICATED, details: 'bad token' });
        const machine = machines.get(chunk.vmId);
        if (!machine) return void call.emit('error', missing());
        if (machine.status !== 'running') return void call.emit('error', refused(status.FAILED_PRECONDITION, `${machine.name} is ${machine.status}, not running`));
        if (machine.execRefused) return void call.emit('error', refused(status.FAILED_PRECONDITION, `${machine.name} is not answering yet`));
        child = spawn('/bin/sh', ['-c', chunk.command], { cwd: machine.dir, detached: true, stdio: ['pipe', 'pipe', 'pipe'],
          env: { PATH, HOME: machine.dir, ...machineEnv, ...machine.env } });
        machine.processes.add(child);
        open = true;
        openStreams++;
        child.stdin.on('error', () => {});
        child.stdout.on('data', data => call.write(generated.ExecChunk.fromPartial({ data })));
        child.stderr.on('data', data => call.write(generated.ExecChunk.fromPartial({ data, isStderr: true })));
        child.on('close', code => {
          machine.processes.delete(child);
          closed();
          if (call.cancelled) return;
          call.write(generated.ExecChunk.fromPartial({ exitCode: code ?? 1 }));
          call.end();
        });
      });
      call.on('end', () => child?.stdin.end());
      call.on('cancelled', () => { closed(); if (child) try { process.kill(-child.pid, 'SIGKILL'); } catch {} });
    }
  }, {
    get: (handlers, name) => handlers[name] ?? ((call, reply) => reply?.({ code: status.UNIMPLEMENTED, details: `${String(name)} is not in the stand-in` }))
  }));
  port = await new Promise((resolve, reject) =>
    server.bindAsync('127.0.0.1:0', ServerCredentials.createInsecure(), (error, bound) => error ? reject(error) : resolve(bound)));

  return {
    url: `http://127.0.0.1:${port}`, token, image, log, machines, snapshots,
    spawnSocketOf,
    streams: () => openStreams,
    // As boxd's own idle timers, or someone's console, put a running machine to sleep.
    suspend: name => put(name, 'suspended'),
    hibernate: name => put(name, 'hibernated'),
    stop: name => put(name, 'stopped'),
    // A machine made under a name here is pending for that many lookups, as a first start pulling its image is.
    firstStarts,
    // Names whose delete boxd refuses (UNAVAILABLE), as a platform hiccup might.
    destroyRefused,
    // Names whose delete returns before getVm stops returning the machine for N polls (or Infinity).
    destroyLinger,
    // Hooks run when rebootVm is called for a machine name.
    onReboot,
    // Names whose route sign-in boxd refuses (UNAVAILABLE).
    proxyAuthRefused,
    // Names whose follow-up getVm right after createVm is refused (so the SDK falls back without confirming isolated).
    createLookupRefused,
    // Names whose isolated flag drops to false once booted.
    dropIsolatedOnBoot,
    // A machine as an earlier turn left it; a boot time of 0 is the SDK's null.
    // `id`: boxd's own id for it, when not its name; `execRefused`: running, but exec never answers.
    async seed(name, { status, bootTimeMs = 0, pendingPolls = Infinity, isolated = true, sshDisabled = true, networks = [], region: seededRegion = region, ...more }) {
      const [vcpu, memoryBytes] = SIZES[0];
      const machine = { name, image, vcpu, memoryBytes, diskBytes: 0, env: {}, dir: join(root, name), processes: new Set(), status, bootTimeMs, pendingPolls, isolated, sshDisabled, networks, region: seededRegion, ...more };
      await mkdir(machine.dir, { recursive: true });
      machines.set(name, machine);
    },
    async close() {
      for (const machine of machines.values()) {
        signal(machine, 'SIGKILL');
        if (machine.socket) await rm(machine.socket, { force: true });
      }
      await new Promise(resolve => server.tryShutdown(resolve));
    }
  };
}
