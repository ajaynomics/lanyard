require "test_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "shellwords"

# The backup scripts, executed rather than read: a real SQLite database is
# snapshotted, staged, restored to a scratch directory and counted. Only
# `docker` is a stub -- one that runs the command on the host with the
# container's /rails/storage mapped to a sandbox directory -- so everything
# the scripts decide for themselves (integrity checks, atomic publish, what
# they refuse to publish) is the real thing.
#
# A backup nobody has restored is a hope. This is the test that restores.
class BackupTest < ActiveSupport::TestCase
  BACKUP = Rails.root.join("ops/backup/durable_assistants-backup.sh")
  RESTORE = Rails.root.join("ops/backup/durable_assistants-restore.sh")
  MONITOR = Rails.root.join("ops/backup/durable_assistants-backup-monitor")
  DATABASES = %w[production production_cache production_queue production_cable].freeze
  # An upload as the Disk service lays it out: <k[0,2]>/<k[2,2]>/<key>.
  UPLOAD = "up10ad7key"

  setup do
    @sandbox = Dir.mktmpdir("backup")
    @storage = File.join(@sandbox, "storage")
    @stage = File.join(@sandbox, "stage")
    FileUtils.mkdir_p([ @storage, File.join(@sandbox, "bin") ])
    stub_docker
    DATABASES.each { |name| create_database(name) }
    create_agent_store
    FileUtils.mkdir_p(File.join(@storage, "up", "10"))
    File.write(File.join(@storage, "up", "10", UPLOAD), "uploaded words")
  end

  teardown { FileUtils.remove_entry(@sandbox) }

  test "the backup names every production database, and no other" do
    production = ActiveRecord::Base.configurations.configs_for(env_name: "production")

    assert_equal DATABASES.sort, production.map { |config| File.basename(config.database, ".sqlite3") }.sort
    assert_includes BACKUP.read, "DATABASES=(#{DATABASES.join(' ')})"
  end

  test "a backup stages every database, intact, with the marker last" do
    _out, stderr, status = run_backup

    assert_predicate status, :success?, stderr
    DATABASES.each do |name|
      staged = File.join(@stage, "backups", "#{name}.sqlite3")
      assert_equal "ok", sqlite(staged, "PRAGMA integrity_check"), name
    end
    assert_equal "2", sqlite(File.join(@stage, "backups", "production.sqlite3"), "SELECT count(*) FROM things")
    assert File.exist?(File.join(@stage, "LAST_STAGED_AT"))
    assert_empty Dir.glob(File.join(@stage, "**", ".incoming.*"), File::FNM_DOTMATCH),
      "scratch names are what borgmatic excludes; none may be left to be archived or mistaken for data"
  end

  test "the Active Storage files are staged beside the databases, without them" do
    _out, stderr, status = run_backup

    assert_predicate status, :success?, stderr
    members = tar_members(File.join(@stage, "backups", "storage.tar"))
    assert_includes members, "./up/10/#{UPLOAD}", "the file a blob row names is not in the backup"
    assert_empty members.grep(/sqlite3|\A\.\/backups/),
      "the live databases and their snapshots travel as snapshots, never inside the tarball"
  end

  test "a restore puts every file the record names back on disk" do
    assert_predicate run_backup.last, :success?
    scratch = File.join(@sandbox, "scratch")

    out, stderr, status = run_restore(File.join(@stage, "backups"), scratch)

    assert_predicate status, :success?, stderr
    assert_match(/storage\.tar: 1 blobs, every file present/, out)
    assert_equal "uploaded words", File.read(File.join(scratch, "storage", "up", "10", UPLOAD))
  end

  test "restore refuses a snapshot whose record names a file it does not have" do
    FileUtils.rm(File.join(@storage, "up", "10", UPLOAD))
    assert_predicate run_backup.last, :success?

    _out, stderr, status = run_restore(File.join(@stage, "backups"))

    assert_not status.success?, "a backup missing an upload was reported as restorable"
    assert_match(/1 of 1 Active Storage blobs have no file/, stderr)
  end

  # The reason `.backup` is used rather than cp: a committed write can still be
  # only in the -wal while a connection holds the database open.
  test "a write that is still only in the live -wal is in the snapshot" do
    live = File.join(@storage, "production.sqlite3")
    holder = SQLite3::Database.new(live)
    holder.execute_batch("PRAGMA journal_mode=WAL; INSERT INTO things (name) VALUES ('uncheckpointed')")
    assert File.size?("#{live}-wal"), "the write was checkpointed; this test would prove nothing"
    assert_equal "2", sqlite_main_file_only(live), "a plain copy of the file would lose the write"

    _out, stderr, status = run_backup

    assert_predicate status, :success?, stderr
    assert_equal "3", sqlite(File.join(@stage, "backups", "production.sqlite3"), "SELECT count(*) FROM things")
  ensure
    holder&.close
  end

  test "restore proves a staged snapshot to a scratch directory and leaves the snapshot alone" do
    assert_predicate run_backup.last, :success?
    snapshot = File.join(@stage, "backups")
    before = Digest::SHA256.file(File.join(snapshot, "production.sqlite3")).hexdigest
    scratch = File.join(@sandbox, "scratch")

    out, stderr, status = run_restore(snapshot, scratch)

    assert_predicate status, :success?, stderr
    assert_match(/production\.sqlite3: integrity_check ok/, out)
    assert_match(/production\.sqlite3: things: 2/, out)
    assert_match(/restore ok/, out)
    assert_equal "2", sqlite(File.join(scratch, "production.sqlite3"), "SELECT count(*) FROM things"),
      "the restored copy answers the same query the live database does"
    assert_equal before, Digest::SHA256.file(File.join(snapshot, "production.sqlite3")).hexdigest,
      "restore opened the snapshot in place instead of a copy"
  end

  # The commands themselves, read from ops/backup/README.md. SQLite applies a -wal left beside a database to whatever
  # file is there, so a copy put over the old one alone would take in the writes it was meant to undo.
  test "the steps to put a backup live bring it back, though the app left its last writes in a -wal" do
    assert_predicate run_backup.last, :success?
    restored = File.join(@sandbox, "restored")
    assert_predicate run_restore(File.join(@stage, "backups"), restored).last, :success?
    File.delete(File.join(@storage, "up", "10", UPLOAD))
    stores = { "production.sqlite3" => "things", "agent/durable.sqlite" => "conversations" }
    stores.each do |name, table|
      leave_in_wal File.join(@storage, name), "DELETE FROM #{table}"
      assert_equal "0", sqlite_copy(File.join(@storage, name), "SELECT count(*) FROM #{table}"), "the -wal holds no write; this test would prove nothing"
    end

    steps = Rails.root.join("ops/backup/README.md").read[/^### Putting a backup live$.*?^((?: {7}[^\n]*\n)+)/m, 1].to_s
    out, status = Open3.capture2e({ "STORAGE" => @storage, "RESTORED" => restored }, "bash", "-ec", steps)

    assert_predicate status, :success?, out
    assert_equal "2", sqlite(File.join(@storage, "production.sqlite3"), "SELECT count(*) FROM things")
    assert_equal "1", sqlite(File.join(@storage, "agent", "durable.sqlite"), "SELECT count(*) FROM conversations")
    assert_equal "uploaded words", File.read(File.join(@storage, "up", "10", UPLOAD))
    assert_equal "0", sqlite(File.join(@storage, "before-restore", "production.sqlite3"), "SELECT count(*) FROM things"), "the old database is kept, with its last writes"
  end

  test "restore without a scratch argument cleans up after itself" do
    assert_predicate run_backup.last, :success?
    tmp = File.join(@sandbox, "tmp")
    FileUtils.mkdir_p(tmp)

    _out, stderr, status = run_restore(File.join(@stage, "backups"), nil, "TMPDIR" => tmp)

    assert_predicate status, :success?, stderr
    assert_empty Dir.children(tmp)
  end

  test "restore refuses a corrupt snapshot" do
    assert_predicate run_backup.last, :success?
    snapshot = File.join(@stage, "backups", "production.sqlite3")
    bytes = File.binread(snapshot)
    File.binwrite(snapshot, bytes[0, 4096] + ("\x00".b * 4096) + bytes[8192..].to_s)

    _out, stderr, status = run_restore(File.join(@stage, "backups"))

    assert_not status.success?, "a damaged snapshot was reported as restorable"
    assert_match(/production\.sqlite3/, stderr)
  end

  test "restore refuses a snapshot without the record" do
    FileUtils.mkdir_p(File.join(@sandbox, "empty"))

    _out, stderr, status = run_restore(File.join(@sandbox, "empty"))

    assert_not status.success?
    assert_match(/no production\.sqlite3/, stderr)
  end

  test "restore refuses a database whose schema did not come back" do
    FileUtils.mkdir_p(File.join(@sandbox, "bare"))
    sqlite(File.join(@sandbox, "bare", "production.sqlite3"), "CREATE TABLE unrelated (id integer)")

    _out, stderr, status = run_restore(File.join(@sandbox, "bare"))

    assert_not status.success?
    assert_match(/schema_migrations/, stderr)
  end

  test "a failed snapshot publishes nothing and keeps yesterday's set" do
    assert_predicate run_backup.last, :success?
    yesterday = File.read(File.join(@stage, "LAST_STAGED_AT"))
    File.binwrite(File.join(@storage, "production_queue.sqlite3"), "not a database" * 100)

    _out, stderr, status = run_backup

    assert_not status.success?
    assert_match(/production_queue\.sqlite3 snapshot failed/, stderr)
    assert_equal yesterday, File.read(File.join(@stage, "LAST_STAGED_AT"))
    assert_equal "2", sqlite(File.join(@stage, "backups", "production.sqlite3"), "SELECT count(*) FROM things")
    assert_empty Dir.glob(File.join(@stage, "**", ".incoming.*"), File::FNM_DOTMATCH)
  end

  test "no running web container is a failure, not an empty success" do
    _out, stderr, status = run_backup("FAKE_DOCKER_NO_CONTAINER" => "1")

    assert_not status.success?
    assert_match(/no running durable_assistants-web container/, stderr)
    assert_not File.exist?(File.join(@stage, "LAST_STAGED_AT"))
  end

  test "the monitor pushes up or down to the URL in the root-only file" do
    secret = File.join(@sandbox, "kuma-url")
    File.write(secret, "https://uptime.example.com/api/push/abc_123\n")
    curl = File.join(@sandbox, "bin", "curl")
    write_executable(curl, "#!/bin/sh\ncat >> #{File.join(@sandbox, 'curl.log').shellescape}\n")
    env = { "BACKUP_MONITOR_SECRET_FILE" => secret, "CURL_BIN" => curl }

    _out, stderr, status = Open3.capture3(env, MONITOR.to_s, "finish")
    assert_predicate status, :success?, stderr
    _out, stderr, status = Open3.capture3(env, MONITOR.to_s, "fail")
    assert_predicate status, :success?, stderr

    sent = File.read(File.join(@sandbox, "curl.log"))
    assert_includes sent, "https://uptime.example.com/api/push/abc_123"
    assert_includes sent, "status=up"
    assert_includes sent, "status=down"
  end

  test "the monitor refuses a missing or malformed push URL" do
    missing = Open3.capture3({ "BACKUP_MONITOR_SECRET_FILE" => File.join(@sandbox, "none") }, MONITOR.to_s, "finish")
    assert_equal 78, missing.last.exitstatus

    secret = File.join(@sandbox, "kuma-url")
    File.write(secret, "http://not-https.example.com/anything\n")
    malformed = Open3.capture3({ "BACKUP_MONITOR_SECRET_FILE" => secret }, MONITOR.to_s, "finish")
    assert_equal 78, malformed.last.exitstatus
  end

  test "the units that run the backup are files, and wire the dead-man push" do
    units = Rails.root.join("ops/backup/systemd")
    service = units.join("durable_assistants-backup.service").read

    assert_match(/^OnFailure=durable_assistants-backup-failure\.service$/, service)
    assert_match(/^ExecStartPost=-.*durable_assistants-backup-monitor finish$/, service)
    assert_match(/durable_assistants-backup-monitor fail/, units.join("durable_assistants-backup-failure.service").read)
    assert_match(/^OnCalendar=/, units.join("durable_assistants-backup.timer").read)
  end

  test "with no BACKUP_STAGE_DIR the backup refuses, and the restore asks for a set" do
    _out, stderr, status = Open3.capture3(sandbox_env.merge("BACKUP_LOG" => File.join(@sandbox, "backup.log")), BACKUP.to_s)
    assert_not_predicate status, :success?
    assert_match(/BACKUP_STAGE_DIR is not set/, stderr)
    assert_empty docker_log

    _out, stderr, status = Open3.capture3(sandbox_env, RESTORE.to_s)
    assert_not_predicate status, :success?
    assert_match(/set BACKUP_STAGE_DIR/, stderr)

    assert_match(/^Environment=BACKUP_STAGE_DIR=\//, Rails.root.join("ops/backup/systemd/durable_assistants-backup.service").read)
  end

  test "BACKUP_SERVICE names the container an install's deployment runs as" do
    _out, stderr, status = run_backup("BACKUP_SERVICE" => "myapp")

    assert_predicate status, :success?, stderr
    assert_equal [ "ps myapp-web" ], docker_log.grep(/\Aps /)
    assert_includes docker_log, "exec myapp-web-production-abc123"
  end

  test "the sidecar keeps running while its store is snapshotted, before the databases" do
    _out, stderr, status = run_backup

    assert_predicate status, :success?, stderr
    staged = File.join(@stage, "backups", "agent-durable.sqlite")
    assert_equal "ok", sqlite(staged, "PRAGMA integrity_check")
    assert_equal "1", sqlite(staged, "SELECT count(*) FROM conversations")
    manifest = JSON.parse(File.read("#{staged}.manifest.json"))
    assert_equal Digest::SHA256.file(staged).hexdigest, manifest.fetch("sha256")
    assert_equal [ "ps durable_assistants-web" ], docker_log.grep(/\Aps /), "no agent container is looked for"
    assert_empty docker_log.grep(/\A(stop|start)\b/), "no container is stopped or started: #{docker_log.inspect}"
    assert docker_log.all? { it.start_with?("ps ", "exec ", "cp ") }, "unexpected docker command: #{docker_log.inspect}"
    snapshotted = File.readlines(File.join(@sandbox, "backup.log")).filter_map { it[/ (\S+) snapshot OK$/, 1] }
    assert_equal [ "agent-durable.sqlite", *DATABASES.map { "#{it}.sqlite3" } ], snapshotted,
      "the Rails databases are taken after the store, so a restored Rails is never older than it"
    assert_empty tar_members(File.join(@stage, "backups", "storage.tar")).grep(%r{\A\./agent/.*\.(sqlite|sock)}),
      "the live agent store travels as its snapshot, never inside the tarball"
  end

  test "a failed store snapshot publishes nothing" do
    File.binwrite(File.join(@storage, "agent", "durable.sqlite"), "not a database" * 100)

    _out, stderr, status = run_backup

    assert_not status.success?
    assert_match(/agent store snapshot failed/, stderr)
    assert_equal [ "ps durable_assistants-web" ], docker_log.grep(/\Aps /)
    assert_empty docker_log.grep(/\A(stop|start)\b/), "no container is stopped or started: #{docker_log.inspect}"
    assert docker_log.all? { it.start_with?("ps ", "exec ", "cp ") }, "unexpected docker command: #{docker_log.inspect}"
    assert_not File.exist?(File.join(@stage, "LAST_STAGED_AT"))
  end

  test "restore proves the agent store against its manifest" do
    assert_predicate run_backup.last, :success?
    out, stderr, status = run_restore(File.join(@stage, "backups"))
    assert_predicate status, :success?, stderr
    assert_match(/agent-durable\.sqlite: manifest sha256 and integrity_check ok/, out)

    staged = File.join(@stage, "backups", "agent-durable.sqlite")
    File.open(staged, "ab") { |file| file.write("tampered") }
    _out, stderr, status = run_restore(File.join(@stage, "backups"))
    assert_not status.success?
    assert_match(/does not match its manifest/, stderr)

    File.delete("#{staged}.manifest.json")
    _out, stderr, status = run_restore(File.join(@stage, "backups"))
    assert_not status.success?
    assert_match(/no manifest/, stderr)
  end

  private

    # A sidecar store with one table and row; the snapshot copies it with
    # the app's own bin/agent-store (node:sqlite), as production does.
    def create_agent_store
      FileUtils.mkdir_p(File.join(@storage, "agent"))
      sqlite(File.join(@storage, "agent", "durable.sqlite"),
        "PRAGMA journal_mode=WAL; CREATE TABLE conversations (id integer PRIMARY KEY); INSERT INTO conversations VALUES (1)")
    end

    # A committed write still only in the -wal, as an app that was killed leaves it: closing would fold it in.
    def leave_in_wal(path, statement)
      holder = SQLite3::Database.new(path)
      holder.execute_batch("PRAGMA journal_mode=WAL; #{statement}")
      %w[ -wal -shm ].each { FileUtils.cp("#{path}#{it}", "#{path}#{it}.kept") }
      FileUtils.cp(path, "#{path}.kept")
      holder.close
      [ "", "-wal", "-shm" ].each { FileUtils.mv("#{path}#{it}.kept", "#{path}#{it}") }
    end

    # Read from a copy, so that looking doesn't fold the -wal in either.
    def sqlite_copy(path, sql)
      Dir.mktmpdir do |directory|
        [ "", "-wal" ].each { FileUtils.cp("#{path}#{it}", File.join(directory, "copy#{it}")) }
        sqlite(File.join(directory, "copy"), sql)
      end
    end

    def docker_log
      path = File.join(@sandbox, "docker.log")
      File.exist?(path) ? File.readlines(path, chomp: true) : []
    end

    def create_database(name)
      path = File.join(@storage, "#{name}.sqlite3")
      statements = [ "CREATE TABLE schema_migrations (version varchar PRIMARY KEY)",
                     "INSERT INTO schema_migrations VALUES ('20260901000000')" ]
      if name == "production"
        statements += [ "CREATE TABLE things (id integer PRIMARY KEY, name text)",
                        "INSERT INTO things (name) VALUES ('a'), ('b')",
                        "CREATE TABLE active_storage_blobs (id integer PRIMARY KEY, key text, service_name text)",
                        "INSERT INTO active_storage_blobs (key, service_name) VALUES ('#{UPLOAD}', 'local')" ]
      end
      sqlite(path, statements.join("; "))
    end

    def tar_members(path)
      out, err, status = Open3.capture3("tar", "-tf", path)
      assert_predicate status, :success?, err
      out.lines.map(&:chomp)
    end

    # What cp would have carried: the main file alone, with its -wal left behind.
    def sqlite_main_file_only(live)
      copy = File.join(@sandbox, "plain-copy.sqlite3")
      FileUtils.cp(live, copy)
      sqlite(copy, "SELECT count(*) FROM things")
    end

    def sqlite(path, sql)
      db = SQLite3::Database.new(path)
      sql.include?(";") ? db.execute_batch(sql) : db.get_first_value(sql).to_s
    ensure
      db&.close
    end

    def run_backup(extra = {})
      env = { "BACKUP_STAGE_DIR" => @stage, "BACKUP_LOG" => File.join(@sandbox, "backup.log") }.merge(extra)
      Open3.capture3(sandbox_env.merge(env), BACKUP.to_s)
    end

    def run_restore(snapshot, scratch = nil, extra = {})
      Open3.capture3(sandbox_env.merge(extra), RESTORE.to_s, snapshot, *scratch)
    end

    # A minimal environment, so a developer's own docker or BACKUP_* variables
    # cannot decide the outcome.
    def sandbox_env
      { "PATH" => "#{File.join(@sandbox, 'bin')}:#{ENV.fetch('PATH')}", "HOME" => ENV.fetch("HOME", nil),
        "FAKE_STORAGE" => @storage, "FAKE_RAILS_BIN" => Rails.root.join("bin").to_s }
    end

    # The container is the host, with /rails/storage pointing at the sandbox.
    def stub_docker
      write_executable(File.join(@sandbox, "bin", "docker"), <<~'SH')
        #!/bin/sh
        remap() { printf '%s' "$1" | sed -e "s#/rails/storage#$FAKE_STORAGE#g" -e "s#/rails/bin/#$FAKE_RAILS_BIN/#g"; }
        case "$1" in
          ps)
            # One running container, named as Kamal names it, for the filter asked.
            filter=$(printf '%s\n' "$@" | sed -n 's/^name=\^//p')
            echo "ps $filter" >>"$FAKE_STORAGE/../docker.log"
            case "$filter" in
              *) [ -n "${FAKE_DOCKER_NO_CONTAINER:-}" ] || echo "$filter-production-abc123" ;;
            esac
            ;;
          exec)
            echo "exec $2" >>"$FAKE_STORAGE/../docker.log"
            shift 2
            for argument in "$@"; do set -- "$@" "$(remap "$argument")"; shift; done
            exec "$@"
            ;;
          cp)
            echo "cp $2 $3" >>"$FAKE_STORAGE/../docker.log"
            cp -- "$(remap "${2#*:}")" "$3"
            ;;
          *)
            echo "$*" >>"$FAKE_STORAGE/../docker.log"
            echo "unexpected docker $*" >&2
            exit 99
            ;;
        esac
      SH
    end

    def write_executable(path, contents)
      File.write(path, contents)
      FileUtils.chmod(0o755, path)
    end
end
