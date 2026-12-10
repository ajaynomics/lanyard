require "test_helper"
require "tmpdir"

# 20261207520000 gives every agent a handle for its address,
# /:username/agents/:handle: its name made fit for an address, numbered past
# one its person's older agent already has, and unique among the agents its
# person made. Run on a database of its own built by the migrations before it.
class AddHandleToAgentsMigrationTest < ActiveSupport::TestCase
  VERSION = 20261207520000
  MADE = "2026-12-01T10:00:00Z"
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("agent-handles")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "each agent's handle is its name, numbered past its person's older agent of that name, and another person's may match" do
    person 1
    person 2
    workspace 1
    workspace 2
    agent 1, person: 1, workspace: 1, name: "Ada Lovelace"
    agent 2, person: 1, workspace: 2, name: "ada lovelace"
    agent 3, person: 2, workspace: 2, name: "Ada Lovelace"
    agent 4, person: 1, workspace: 1, name: "Robin's Desk!"
    agent 5, person: 1, workspace: 1, name: "✨"

    run_migrations { it == VERSION }

    assert_equal [ "ada-lovelace", "ada-lovelace-2", "ada-lovelace", "robin-s-desk", "assistant" ],
      @connection.select_values("SELECT handle FROM agents ORDER BY id")
    assert_raises(ActiveRecord::RecordNotUnique) { agent 6, person: 1, workspace: 1, name: "Copy", handle: "ada-lovelace" }
  end

  private
    def person(id)
      @connection.execute("INSERT INTO users (id, oidc_sub, name, email, created_at, updated_at) VALUES " \
        "(#{id}, 'sub-#{id}', 'P#{id}', 'p#{id}@example.com', '#{MADE}', '#{MADE}')")
    end

    def workspace(id)
      @connection.execute("INSERT INTO workspaces (id, name, personal, created_at, updated_at) VALUES (#{id}, 'W#{id}', 0, '#{MADE}', '#{MADE}')")
    end

    def agent(id, person:, workspace:, name:, handle: nil)
      columns = handle ? ", handle" : ""
      values = handle ? ", #{@connection.quote(handle)}" : ""
      @connection.execute("INSERT INTO agents (id, user_id, workspace_id, name, instructions, model, email_name, created_at, updated_at#{columns}) VALUES " \
        "(#{id}, #{person}, #{workspace}, #{@connection.quote(name)}, 'Help.', 'm', 'a#{id}', '#{MADE}', '#{MADE}'#{values})")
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
