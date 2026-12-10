require "test_helper"
require "tmpdir"

# 20261207220000 starts a trial for everyone already signed up self-serve:
# APP__TRIAL_DAYS from the deploy, as if they signed up then. Nobody whose
# own workspace is ordinary gets one, even in someone's self-serve workspace.
# Run on a database of its own built by the migrations before it.
class AddTrialToUsersMigrationTest < ActiveSupport::TestCase
  VERSION = 20261207220000
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("trial")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "each self-serve person's trial ends APP__TRIAL_DAYS after the deploy; nobody else gets one" do
    made = "2026-12-01T10:00:00Z"
    @connection.execute("INSERT INTO users (id, oidc_sub, name, email, created_at, updated_at) VALUES " \
      "(1, 'a', 'Maya', 'maya@example.com', '#{made}', '#{made}'), (2, 'b', 'Sam', 'sam@example.com', '#{made}', '#{made}')")
    @connection.execute("INSERT INTO workspaces (id, name, personal, self_serve, created_at, updated_at) VALUES " \
      "(1, '', 1, 1, '#{made}', '#{made}'), (2, '', 1, 0, '#{made}', '#{made}')")
    @connection.execute("INSERT INTO workspace_memberships (workspace_id, user_id, role, created_at, updated_at) VALUES " \
      "(1, 1, 'owner', '#{made}', '#{made}'), (2, 2, 'owner', '#{made}', '#{made}'), (1, 2, 'member', '#{made}', '#{made}')")

    freeze_time do
      with_setting(:app, :trial_days, 3) { run_migrations { it == VERSION } }

      ends = @connection.select_rows("SELECT id, trial_ends_at, trial_reminded_at FROM users ORDER BY id")
        .map { |id, at, reminded| [ id, at && Time.zone.parse(at.to_s), reminded ] }
      assert_equal [ [ 1, 3.days.from_now, nil ], [ 2, nil, nil ] ], ends
    end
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
