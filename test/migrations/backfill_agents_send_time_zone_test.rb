require "test_helper"
require "tmpdir"

# 20261206280000 gives a self-serve workspace's agents with no sending zone
# the one sign-up now saves (User#take_time_zone): the owner's browser zone,
# else their confirmed cell's (PhoneNumberOrder::Place.time_zone). A zone
# already set, and any other workspace's agents, stay as they are. Run on a
# database of its own built by the migrations before it.
class BackfillAgentsSendTimeZoneMigrationTest < ActiveSupport::TestCase
  VERSION = 20261206280000
  MADE = "2026-12-01T10:00:00Z"
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("send-time-zone")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "a self-serve agent with no zone takes its owner's browser zone, else their confirmed cell's" do
    person 1, browser_time_zone: "Pacific Time (US & Canada)"
    person 2, cell: "6475550100"
    person 3, cell: "4165550100", confirmed: false
    person 4
    [ 1, 2, 3, 4 ].each { workspace it, owner: it, self_serve: true }
    agent 1, workspace: 1
    agent 2, workspace: 2
    agent 3, workspace: 3
    agent 4, workspace: 4

    run_migrations { it == VERSION }

    assert_equal [ "Pacific Time (US & Canada)", "America/Toronto", nil, nil ], send_time_zones
  end

  test "a zone already set, and another workspace's agents, are left as they are" do
    person 1, browser_time_zone: "Pacific Time (US & Canada)", cell: "6475550100"
    workspace 1, owner: 1, self_serve: true
    workspace 2, owner: 1, self_serve: false
    agent 1, workspace: 1, send_time_zone: "Europe/London"
    agent 2, workspace: 2

    run_migrations { it == VERSION }

    assert_equal [ "Europe/London", nil ], send_time_zones
  end

  private
    def person(id, browser_time_zone: nil, cell: nil, confirmed: true)
      @connection.execute("INSERT INTO users (id, oidc_sub, name, email, browser_time_zone, created_at, updated_at) VALUES " \
        "(#{id}, 'sub-#{id}', 'P#{id}', 'p#{id}@example.com', #{@connection.quote(browser_time_zone)}, '#{MADE}', '#{MADE}')")
      @cells = (@cells || {}).merge(id => [ cell, confirmed ]) if cell
    end

    def workspace(id, owner:, self_serve:)
      @connection.execute("INSERT INTO workspaces (id, name, personal, self_serve, created_at, updated_at) VALUES " \
        "(#{id}, 'W#{id}', 0, #{self_serve ? 1 : 0}, '#{MADE}', '#{MADE}')")
      @connection.execute("INSERT INTO workspace_memberships (workspace_id, user_id, role, created_at, updated_at) VALUES " \
        "(#{id}, #{owner}, 'owner', '#{MADE}', '#{MADE}')")
    end

    def agent(id, workspace:, send_time_zone: nil)
      owner = @connection.select_value("SELECT user_id FROM workspace_memberships WHERE workspace_id = #{workspace} AND role = 'owner'")
      @connection.execute("INSERT INTO agents (id, user_id, workspace_id, name, instructions, model, email_name, send_time_zone, created_at, updated_at) VALUES " \
        "(#{id}, #{owner}, #{workspace}, 'A#{id}', 'Help.', 'm', 'a#{id}', #{@connection.quote(send_time_zone)}, '#{MADE}', '#{MADE}')")
      cell, confirmed = @cells&.delete(owner)
      return unless cell
      @connection.execute("INSERT INTO approval_phones (user_id, agent_id, number, confirmed_at, created_at, updated_at) VALUES " \
        "(#{owner}, #{id}, '#{cell}', #{confirmed ? "'#{MADE}'" : "NULL"}, '#{MADE}', '#{MADE}')")
    end

    def send_time_zones = @connection.select_values("SELECT send_time_zone FROM agents ORDER BY id")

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
