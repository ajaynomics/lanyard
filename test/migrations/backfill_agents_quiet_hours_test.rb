require "test_helper"
require "tmpdir"

# 20261207470000 gives a self-serve workspace's agents that have a sending
# zone and no hours the 08:00 to 21:00 sign-up now sets (User#take_time_zone).
# Hours already set, an agent with no zone, and any other workspace's agents
# stay as they are. Run on a database of its own built by the migrations before it.
class BackfillAgentsQuietHoursMigrationTest < ActiveSupport::TestCase
  VERSION = 20261207470000
  MADE = "2026-12-01T10:00:00Z"
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("quiet-hours")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
    @connection.execute("INSERT INTO users (id, oidc_sub, name, email, created_at, updated_at) VALUES (1, 'sub-1', 'P1', 'p1@example.com', '#{MADE}', '#{MADE}')")
    workspace 1, self_serve: true
    workspace 2, self_serve: false
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "a self-serve agent with a zone and no hours takes 08:00 to 21:00; others stay as they are" do
    agent 1, workspace: 1, zone: "America/Toronto"
    agent 2, workspace: 1, zone: "Europe/London", from: "09:00", to: "17:00"
    agent 3, workspace: 1, zone: nil
    agent 4, workspace: 2, zone: "America/Toronto"

    run_migrations { it == VERSION }

    assert_equal [ [ "08:00", "21:00", "America/Toronto" ], [ "09:00", "17:00", "Europe/London" ], [ nil, nil, nil ], [ nil, nil, "America/Toronto" ] ],
      @connection.select_rows("SELECT send_from, send_until, send_time_zone FROM agents ORDER BY id")
  end

  private
    def workspace(id, self_serve:)
      @connection.execute("INSERT INTO workspaces (id, name, personal, self_serve, created_at, updated_at) VALUES " \
        "(#{id}, 'W#{id}', 0, #{self_serve ? 1 : 0}, '#{MADE}', '#{MADE}')")
    end

    def agent(id, workspace:, zone:, from: nil, to: nil)
      values = [ zone, from, to ].map { @connection.quote(it) }.join(", ")
      @connection.execute("INSERT INTO agents (id, user_id, workspace_id, name, instructions, model, email_name, send_time_zone, send_from, send_until, created_at, updated_at) VALUES " \
        "(#{id}, 1, #{workspace}, 'A#{id}', 'Help.', 'm', 'a#{id}', #{values}, '#{MADE}', '#{MADE}')")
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
