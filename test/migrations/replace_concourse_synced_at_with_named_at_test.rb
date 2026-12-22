require "test_helper"
require "tmpdir"

# 20261215005600 replaces concourse_synced_at with concourse_home_named_at, when a
# person named a workspace's Concourse home, or none (Workspace#concourse_syncs?).
# A home the install named (synced_at set) stays the install's; any other was a person's.
# Run on a database of its own built by the migrations before it.
class ReplaceConcourseSyncedAtWithNamedAtMigrationTest < ActiveSupport::TestCase
  VERSION = 20261215005600
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("concourse-home")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "a home a person named is marked as theirs; one the install named, or none, is not; synced_at goes" do
    made = "2026-12-01T10:00:00Z"
    @connection.execute("INSERT INTO workspaces (id, name, personal, self_serve, concourse_home, concourse_synced_at, created_at, updated_at) VALUES " \
      "(1, 'Named', 0, 0, 'acme', NULL, '#{made}', '#{made}'), (2, 'Synced', 0, 0, 'crew-org', '#{made}', '#{made}', '#{made}'), " \
      "(3, 'Unnamed', 0, 0, NULL, NULL, '#{made}', '#{made}')")

    run_migrations { it == VERSION }

    marked = @connection.select_rows("SELECT id, concourse_home_named_at IS NOT NULL FROM workspaces ORDER BY id")
    assert_equal [ [ 1, 1 ], [ 2, 0 ], [ 3, 0 ] ], marked
    assert_not @connection.column_exists?(:workspaces, :concourse_synced_at)

    run_migrations(:down) { it == VERSION }
    synced = @connection.select_rows("SELECT id, concourse_synced_at IS NOT NULL FROM workspaces ORDER BY id")
    assert_equal [ [ 1, 0 ], [ 2, 1 ], [ 3, 0 ] ], synced
    assert_not @connection.column_exists?(:workspaces, :concourse_home_named_at)
  end

  private
    def run_migrations(direction = :up)
      Dir[Rails.root.join("db/migrate/*.rb")].sort_by { File.basename(it).to_i }.each do |file|
        version, name = File.basename(file, ".rb").match(/\A(\d+)_(.+)\z/).captures
        next unless yield version.to_i
        class_name = name.sub(/\..+\z/, "").camelize
        Object.send(:remove_const, class_name) if Object.const_defined?(class_name)
        load file
        @connection.transaction { class_name.constantize.new(class_name, version.to_i).exec_migration(@connection, direction) }
      end
    end
end
