require "test_helper"
require "securerandom"
require "tmpdir"

# Verifies the live -> T1 -> T2 migration chain in strict chronological order
# (20261222230000 -> 20261223000000 -> 20261223000001) on a scratch database
# pre-populated with live rows in agents, telnyx_numbers, approval_phones, and
# dispatches. Runs on SQLite everywhere and also on PostgreSQL in PG CI.
class TelnyxT1T2MigrationChainTest < ActiveSupport::TestCase
  T1_VERSION = 20261222230000
  T2_VERSIONS = [ 20261223000000, 20261223000001 ].freeze
  CHAIN = [ T1_VERSION, *T2_VERSIONS ].freeze

  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("telnyx-t1-t2-chain")
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory) if @directory && Dir.exist?(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  # Not that they are the newest: the next migration comes after them.
  test "migration files exist in strict live -> T1 -> T2 chronological order" do
    versions = Dir[Rails.root.join("db/migrate/*.rb")].map { File.basename(it).to_i }.sort

    assert_equal CHAIN, versions & CHAIN
  end

  test "live -> T1 -> T2 migrates cleanly on SQLite and preserves existing rows" do
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    assert_chain_preserves_rows(Scratch.lease_connection)
  end

  if ActiveRecord::Base.connection_db_config.adapter == "postgresql"
    test "live -> T1 -> T2 migrates cleanly on PostgreSQL and preserves existing rows" do
      here = ActiveRecord::Base.lease_connection
      name = "telnyx_chain_#{Process.pid}_#{SecureRandom.hex(4)}"
      here.create_database(name)
      uri = URI(ActiveRecord::Base.connection_db_config.configuration_hash[:url] || ENV.fetch("DATABASE_URL"))
      Scratch.establish_connection(uri.dup.tap { it.path = "/#{name}" }.to_s)
      assert_chain_preserves_rows(Scratch.lease_connection)
    ensure
      Scratch.remove_connection
      here&.drop_database(name) if name
    end
  end

  private
    def assert_chain_preserves_rows(connection)
      build_live_schema(connection)
      seed_live_rows(connection)

      run_migration(connection, T1_VERSION)

      assert connection.column_exists?(:telnyx_numbers, :registered_at)
      assert connection.column_exists?(:approval_phones, :code_message_id)
      assert connection.index_exists?(:approval_phones, :code_message_id)
      assert connection.index_exists?(:dispatches, :provider_id)

      T2_VERSIONS.each { run_migration(connection, it) }

      assert connection.table_exists?(:voicemails)
      assert connection.index_exists?(:voicemails, :recording_sid, unique: true)
      assert connection.index_exists?(:voicemails, :call_session_id, unique: true)
      assert connection.column_exists?(:agents, :phone_number_assigned_at)
      assert connection.column_exists?(:voicemails, :transcription_attempts)

      # Existing rows survive intact with nullable new columns defaulting cleanly.
      assert_equal [ [ 1, "Jane", "8025550162", nil ] ],
        connection.select_rows("SELECT id, name, phone_number, phone_number_assigned_at FROM agents")
      assert_equal [ [ 1, "8025550162", "mp-live-1", nil ] ],
        connection.select_rows("SELECT id, number, messaging_profile_id, registered_at FROM telnyx_numbers")
      assert_equal [ [ 1, 1, 1, "6045550199", nil ] ],
        connection.select_rows("SELECT id, user_id, agent_id, number, code_message_id FROM approval_phones")
      assert_equal [ [ 1, 1, "send_text", "telnyx-msg-1" ] ],
        connection.select_rows("SELECT id, invocation_id, tool_name, provider_id FROM dispatches")

      # New voicemails table links cleanly to pre-existing agents and enforces unique recording_sid.
      now = "2026-12-23 06:00:00"
      connection.execute(
        "INSERT INTO voicemails (agent_id, recording_sid, call_session_id, created_at, updated_at) " \
        "VALUES (1, 'rec-chain-1', 'sess-chain-1', '#{now}', '#{now}')"
      )
      assert_equal [ [ 1, "rec-chain-1", "sess-chain-1", 0 ] ],
        connection.select_rows("SELECT agent_id, recording_sid, call_session_id, transcription_attempts FROM voicemails")
    end

    def build_live_schema(connection)
      connection.create_table(:agents) do |t|
        t.string :name, null: false
        t.string :phone_number
        t.timestamps
      end
      connection.create_table(:telnyx_numbers) do |t|
        t.string :number, null: false
        t.string :messaging_profile_id, null: false
        t.timestamps
      end
      connection.add_index :telnyx_numbers, :number, unique: true
      connection.create_table(:approval_phones) do |t|
        t.integer :user_id, null: false
        t.integer :agent_id, null: false
        t.string :number, null: false
        t.integer :attempts, default: 0, null: false
        t.timestamps
      end
      connection.create_table(:dispatches) do |t|
        t.integer :invocation_id, null: false
        t.string :key, null: false
        t.string :tool_name, null: false
        t.string :state, default: "pending", null: false
        t.string :sender, null: false
        t.string :fingerprint, null: false
        t.string :provider_id
        t.integer :checks, default: 0, null: false
        t.timestamps
      end
    end

    def seed_live_rows(connection)
      now = "2026-12-22 20:00:00"
      connection.execute("INSERT INTO agents (id, name, phone_number, created_at, updated_at) VALUES (1, 'Jane', '8025550162', '#{now}', '#{now}')")
      connection.execute("INSERT INTO telnyx_numbers (id, number, messaging_profile_id, created_at, updated_at) VALUES (1, '8025550162', 'mp-live-1', '#{now}', '#{now}')")
      connection.execute("INSERT INTO approval_phones (id, user_id, agent_id, number, attempts, created_at, updated_at) VALUES (1, 1, 1, '6045550199', 0, '#{now}', '#{now}')")
      connection.execute("INSERT INTO dispatches (id, invocation_id, key, tool_name, state, sender, fingerprint, provider_id, checks, created_at, updated_at) VALUES (1, 1, 'k-1', 'send_text', 'sent', '8025550162', 'fp-1', 'telnyx-msg-1', 0, '#{now}', '#{now}')")
    end

    def run_migration(connection, target_version)
      file = Dir[Rails.root.join("db/migrate/#{target_version}_*.rb")].sole
      version, name = File.basename(file, ".rb").match(/\A(\d+)_(.+)\z/).captures
      class_name = name.sub(/\..+\z/, "").camelize
      Object.send(:remove_const, class_name) if Object.const_defined?(class_name)
      load file
      connection.transaction { class_name.constantize.new(class_name, version.to_i).exec_migration(connection, :up) }
    end
end
