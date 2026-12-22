import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { privateDir } from './processes.mjs';

// A stand-in for `ssh`, run as pi-env runs it: the options, then `-- host`,
// then the command. It plays the machine's host key against the known-hosts
// file pi-env names, as OpenSSH does, and runs the command here, in the
// machine's stand-in home. Once the machine has an authorized_keys file, it
// lets in only the keys there, as sshd does. Everything else (pi-env's detection, the daemon's
// upload and hash check, the daemon itself) is real.
export async function standIn(t, initialKey) {
  const root = await privateDir('omakase-ssh-');
  const home = join(root, 'home'); await mkdir(home);
  const hostKey = () => {
    const file = join(root, `host-${Math.random().toString(36).slice(2)}`);
    execFileSync('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', file]);
    return readFileSync(`${file}.pub`, "utf8").split(' ').slice(0, 2).join(' ');
  };
  const program = join(root, 'ssh');
  await writeFile(program, `#!/usr/bin/env bash
args=("$@")
# As OpenSSH does, everything after the host is the command, joined by spaces.
for ((i=0;i<\${#args[@]};i++)); do [ "\${args[i]}" = -- ] && { host="\${args[i+1]}"; command="\${args[*]:i+2}"; break; }; done
for a in "\${args[@]}"; do case "$a" in
  UserKnownHostsFile=*) known="\${a#*=}"; known="\${known//\\"/}" ;; StrictHostKeyChecking=*) strict="\${a#*=}" ;; HostKeyAlias=*) alias="\${a#*=}" ;;
  IdentityFile=*) identity="\${a#*=}"; identity="\${identity//\\"/}" ;;
esac; done
echo "$host as $(for ((i=0;i<\${#args[@]};i++)); do [ "\${args[i]}" = -l ] && echo "\${args[i+1]}"; done)" >> "${root}/destinations"
port=$(for ((i=0;i<\${#args[@]};i++)); do [ "\${args[i]}" = -p ] && echo "\${args[i+1]}"; done)
echo "$host $port $alias $strict" >> "${root}/endpoints"
present=$(awk -v a="$alias" '$1==a {print $2" "$3}' "$known" 2>/dev/null)
key=$(cat "${root}/host-key")
if [ -z "$present" ]; then
  if [ "$strict" = accept-new ]; then echo "$alias $key" >> "$known"; else echo "Host key verification failed." >&2; exit 255; fi
elif [ "$present" != "$key" ]; then echo "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!" >&2; exit 255; fi
if [ -f "${root}/authorized_keys" ] && ! grep -qxF "$(cut -d' ' -f1,2 "$identity.pub")" "${root}/authorized_keys"; then
  echo "jordan@$host: Permission denied (publickey)." >&2; exit 255; fi
# A machine may name its own PATH, to have a program or not.
[ -f "${root}/path" ] && PATH=$(cat "${root}/path")
cd "${home}" && HOME="${home}" exec sh -c "$command"
`, { mode: 0o755 });
  const machine = { root, home, program, dir: join(root, 'sidecar-ssh'),
    async presents(key) { await writeFile(join(root, 'host-key'), key); },
    async authorizes(key) { await writeFile(join(root, 'authorized_keys'), `${key.split(' ').slice(0, 2).join(' ')}\n`, { flag: 'a' }); },
    fingerprint(key) {
      const file = join(root, 'fp.pub'); writeFileSync(file, `${key}\n`);
      return execFileSync('ssh-keygen', ['-lf', file], { encoding: 'utf8' }).split(/\s+/)[1];
    },
    destinations: async () => (await readFile(join(root, 'destinations'), 'utf8')).trim().split('\n'),
    hostKey };
  await machine.presents(initialKey ?? hostKey());
  return machine;
}
