# Backups

One deployment's backup, run on its host by a systemd timer. The scripts take
`BACKUP_SERVICE`, the deployment's Kamal service name (`durable_assistants`
unless its destination sets its own `service:`), and name everything after it:
the web container `<service>-web-…` and the monitor's URL
file `/etc/<service>-backup-uptime-kuma-url`. `BACKUP_STAGE_DIR` names the stage
directory the host's backup archives, such as
`/var/backups/<service>-backup`; it has no default, and the scripts refuse to
run without it rather than stage where nothing archives. `BACKUP_LOG` and
`BACKUP_MONITOR_SECRET_FILE` can also be set on their own.

`durable_assistants-backup.sh` snapshots every production SQLite database inside
the web container (`sqlite3 .backup`, then `PRAGMA integrity_check`), streams
the Active Storage files out of the same volume as `storage.tar`, and publishes
the whole set atomically into the stage directory, which the host's borgmatic
archives. Nothing is published unless every snapshot passed, and the
`LAST_STAGED_AT` marker is written last.

`durable_assistants-restore.sh` proves a set: it restores into a scratch
directory, checks integrity, reads every table of the record, unpacks
`storage.tar` and checks that every blob the record names has its file.

    BACKUP_STAGE_DIR=/var/backups/<service>-backup ops/backup/durable_assistants-restore.sh  # the latest stage
    ops/backup/durable_assistants-restore.sh <extracted-archive>/backups /tmp/look-here

### Putting a backup live

For an install on SQLite. Each database's last writes may be in a `-wal` file beside it, and SQLite applies that file to
whatever database it finds there, a restored one too. So the old files are moved aside together, never copied over.

If an upgrade stops partway, you don't need the backup yet. The step it was on is put back as it was. Start the app
again and it carries on. If it stops at the same step again, go back to the backup you made before upgrading. Anything
added after the backup was made won't be in it.

1. Restore the set to a directory you name, as above. Go on only if it ends `restore ok`.
2. Stop the web, job and agent containers, and check that none is running.
3. As root on the host, set `STORAGE` to the volume's directory
   (`docker volume inspect -f '{{ .Mountpoint }}' <service>_storage`) and `RESTORED` to the directory from step 1. Then
   move the old databases aside, with their `-wal` and `-shm` files, and put the backup in their place:

       (set -eu
       mkdir "$STORAGE/before-restore"
       mv "$STORAGE"/production*.sqlite3* "$STORAGE"/agent/durable.sqlite* "$STORAGE/before-restore/"
       cp "$RESTORED"/production*.sqlite3 "$STORAGE/"
       cp "$RESTORED/agent-durable.sqlite" "$STORAGE/agent/durable.sqlite"
       cp -R "$RESTORED"/storage/. "$STORAGE/"
       chown -R --reference="$STORAGE/before-restore/production.sqlite3" "$STORAGE")

4. Start the version the backup came from. A newer one upgrades it as it starts.
   The job queue comes back as it was too, so an email or text that was waiting then may be sent again.
5. Once the app is right, delete `before-restore`.

`durable_assistants-backup-monitor` pushes each run's result to an Uptime Kuma
push monitor (a dead-man: a missed heartbeat means the timer, the script, or the
host stopped). The push URL is a credential and lives in a root-only file, never
in the repository.

`test/backup_test.rb` runs the real scripts against real SQLite files and a real
tarball, with only `docker` stubbed. It also fails if a
database is added to `config/database.yml` and not to the backup.

## The office

`durable_assistants-office-backup.sh` backs up the office's accessories
(`docs/office.md`, which has the restore steps) into its own
`BACKUP_STAGE_DIR` (`/var/backups/<service>-office-backup`, say), one checked generation per run, the
newest two kept. Its units in `systemd/` run as the docker group, before the
app's backup, with a push monitor of their own
(`/etc/<service>-office-backup-uptime-kuma-url`). Install them as below, the
same way. `test/office_backup_test.rb` runs the real script against a stand-in
`docker`.

## Installing the units (operator steps; CI never installs them)

`ops/backup/systemd/` holds example units. An install copies them into its own
folder (for example `ops/backup/<host>/`), renamed after its service, with
`BACKUP_SERVICE` and `BACKUP_STAGE_DIR` set for it, and keeps them as its own files
(`docs/deployments.md`). The scripts are copied to the host:

    sudo install -d /usr/local/lib/<service>-backup
    sudo install -m 755 ops/backup/durable_assistants-backup.sh \
      ops/backup/durable_assistants-office-backup.sh \
      ops/backup/durable_assistants-backup-monitor /usr/local/lib/<service>-backup/
    sudo cp ops/backup/<host>/* /etc/systemd/system/
    sudo systemctl daemon-reload
    sudo systemctl enable --now <service>-backup.timer

Create a push monitor in Uptime Kuma (heartbeat just over 24 hours), then write
its URL where the service user cannot read it:

    sudo install -m 600 -o root -g root /dev/stdin /etc/<service>-backup-uptime-kuma-url
    # paste https://<kuma>/api/push/<token>, newline, ctrl-d

Re-copy the two scripts whenever they change in the repository.

A host whose borgmatic cannot reach another host's stage directory needs that
set pulled to it, with its own monitor so a stale set pages: refuse a set
older than 26 hours. There is no pull script here yet.

### Proving it

    sudo systemctl start <service>-backup.service
    BACKUP_STAGE_DIR=/var/backups/<service>-backup ops/backup/durable_assistants-restore.sh

The Kuma monitor should show a fresh `up` push.

## The agent sidecar's store (PI_DURABLE=1)

`durable_assistants-backup.sh` also snapshots the `agent` container's retained
store with `bin/agent-store` in the web container while the sidecar runs,
then the database snapshots: the sidecar is never stopped.
The set gains `agent-durable.sqlite` and its manifest;
`durable_assistants-restore.sh` checks the snapshot's SHA-256 against the
manifest and runs `integrity_check`. `docs/agent.md` has the restore-to-live
steps.
