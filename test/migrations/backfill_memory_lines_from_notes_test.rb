require "test_helper"
require "tmpdir"

# 20261215090000 copies each note row into its agent's memory log once, as
# a note line keeping its key, body and last change, and leaves the notes
# as they are. Run on a database of its
# own built by the migrations before it.
class BackfillMemoryLinesFromNotesMigrationTest < ActiveSupport::TestCase
  VERSION = 20261215090000
  MADE = "2026-12-01T10:00:00Z"
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("memory-backfill")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
    insert "users", id: 1, oidc_sub: "sub-1", name: "P1", email: "p1@example.com"
    insert "workspaces", id: 1, name: "W1", personal: false
    [ 1, 2 ].each { insert "agents", id: it, user_id: 1, workspace_id: 1, name: "A#{it}", instructions: "Help.", model: "m", email_name: "a#{it}" }
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "each note becomes one note line with its key, body and last change; a second run adds nothing; the notes stay" do
    insert "notes", id: 1, agent_id: 1, key: "seats", body: "Window", updated_at: "2026-12-03T09:00:00Z"
    insert "notes", id: 2, agent_id: 2, key: "seats", body: "Aisle"
    insert "notes", id: 3, agent_id: 1, key: "../escape", body: "From before the key rule"
    notes = @connection.select_rows("SELECT id, agent_id, key, body, updated_at FROM notes ORDER BY id")

    2.times { run_migrations { it == VERSION } }

    assert_equal [ [ 1, "note", "seats", "Window" ], [ 2, "note", "seats", "Aisle" ], [ 1, "note", "../escape", "From before the key rule" ] ],
      @connection.select_rows("SELECT agent_id, kind, key, body FROM memory_lines ORDER BY id")
    assert_equal 3, @connection.select_value("SELECT COUNT(*) FROM memory_lines m JOIN notes n ON n.agent_id = m.agent_id AND n.key = m.key " \
      "WHERE m.created_at = n.updated_at AND m.updated_at = n.updated_at"), "each dated when its note last changed"
    assert_equal notes, @connection.select_rows("SELECT id, agent_id, key, body, updated_at FROM notes ORDER BY id")
  end

  test "a key an agent's log already holds keeps what the log says" do
    insert "notes", id: 1, agent_id: 1, key: "seats", body: "Window"
    insert "memory_lines", id: 1, agent_id: 1, kind: "forget", key: "seats"

    run_migrations { it == VERSION }

    assert_equal [ [ "forget", nil ] ], @connection.select_rows("SELECT kind, body FROM memory_lines")
  end

  # A key may be stored sealed on either side (EncryptsContent).
  test "a key the log holds is found whether the note or the log stored it sealed" do
    insert "notes", id: 1, agent_id: 1, key: sealed("seats"), body: "Window"
    insert "memory_lines", id: 1, agent_id: 1, kind: "forget", key: "seats"
    insert "notes", id: 2, agent_id: 2, key: "seats", body: "Window"
    insert "memory_lines", id: 2, agent_id: 2, kind: "note", key: sealed("seats"), body: "Aisle"
    insert "notes", id: 3, agent_id: 1, key: "plan", body: "First"
    insert "notes", id: 4, agent_id: 1, key: sealed("plan"), body: "Second"

    run_migrations { it == VERSION }

    assert_equal [ [ 1, nil ], [ 2, "Aisle" ], [ 3, "First" ] ], @connection.select_rows("SELECT id, body FROM memory_lines ORDER BY id")
  end

  private
    def sealed(key)
      type = Note.type_for_attribute(:key)
      type = type.cast_type until type.is_a?(ActiveRecord::Encryption::EncryptedAttributeType)
      ActiveRecord::Encryption::Encryptor.new.encrypt(key, key_provider: type.key_provider, cipher_options: { deterministic: true })
    end

    def insert(table, **values)
      values = { created_at: MADE, updated_at: MADE }.merge(values)
      @connection.execute("INSERT INTO #{table} (#{values.keys.join(", ")}) VALUES (#{values.values.map { @connection.quote(it) }.join(", ")})")
    end

    def run_migrations
      Dir[Rails.root.join("db/migrate/*.rb")].sort_by { File.basename(it).to_i }.each do |file|
        version, name = File.basename(file, ".rb").match(/\A(\d+)_(.+)\z/).captures
        next unless yield version.to_i
        class_name = name.sub(/\..+\z/, "").camelize
        Object.send(:remove_const, class_name) if Object.const_defined?(class_name)
        load file
        @connection.transaction { class_name.constantize.new(class_name, version.to_i).exec_migration(@connection, :up) }
      end
    end
end
