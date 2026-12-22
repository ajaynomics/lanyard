require "test_helper"
require "tmpdir"

# 20261218080000 adds users.show_work (Show assistant work, Settings › You), off for anyone new, and turns it on
# for everyone already here whose own workspace is not self-serve. A self-serve owner keeps it off, and so does
# a member of someone else's self-serve workspace only if that is all they have: owning an ordinary one turns it on.
# Run on a database of its own built by the migrations before it.
class AddShowWorkToUsersMigrationTest < ActiveSupport::TestCase
  VERSION = 20261218080000
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("show-work")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "everyone already here whose own workspace is ordinary sees the work; a self-serve owner doesn't" do
    made = "2026-12-01T10:00:00Z"
    @connection.execute("INSERT INTO users (id, oidc_sub, name, email, created_at, updated_at) VALUES " \
      "(1, 'a', 'Maya', 'maya@example.com', '#{made}', '#{made}'), (2, 'b', 'Sam', 'sam@example.com', '#{made}', '#{made}')")
    @connection.execute("INSERT INTO workspaces (id, name, personal, self_serve, created_at, updated_at) VALUES " \
      "(1, '', 1, 1, '#{made}', '#{made}'), (2, '', 1, 0, '#{made}', '#{made}')")
    @connection.execute("INSERT INTO workspace_memberships (workspace_id, user_id, role, created_at, updated_at) VALUES " \
      "(1, 1, 'owner', '#{made}', '#{made}'), (2, 2, 'owner', '#{made}', '#{made}'), (1, 2, 'member', '#{made}', '#{made}')")

    run_migrations { it == VERSION }

    shown = @connection.select_rows("SELECT id, show_work FROM users ORDER BY id").map { |id, on| [ id, ActiveModel::Type::Boolean.new.cast(on) ] }
    assert_equal [ [ 1, false ], [ 2, true ] ], shown

    @connection.execute("INSERT INTO users (id, oidc_sub, name, email, created_at, updated_at) VALUES (3, 'c', 'Lee', 'lee@example.com', '#{made}', '#{made}')")
    assert_equal false, ActiveModel::Type::Boolean.new.cast(@connection.select_value("SELECT show_work FROM users WHERE id = 3")), "someone new starts with it off"
    column = @connection.columns(:users).find { it.name == "show_work" }
    assert_not column.null, "on or off, never unset"
  end

  private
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
