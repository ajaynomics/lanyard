require "test_helper"
require "tmpdir"

# 20261218090100 adds If I miss something (users.when_missed: app, text or email).
# Each person keeps what they had: an owner of any agent whose cards went by text (agents.texts_approvals) is on
# text, everyone else on email. A member is never moved by another owner's agent. Run on a database of its own
# built by the migrations before it.
class AddWhenMissedToUsersMigrationTest < ActiveSupport::TestCase
  VERSION = 20261218090100
  MADE = "2026-12-01T10:00:00Z"
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("when-missed")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "an owner of an agent that texted its cards is on text; a member of it, another owner and a person with no agent are on email" do
    (1..4).each { person it }
    workspace 1, owner: 1, members: [ 2 ]
    agent 1, workspace: 1, texts_approvals: false
    agent 2, workspace: 1, texts_approvals: true
    workspace 2, owner: 3
    agent 3, workspace: 2, texts_approvals: false

    run_migrations { it == VERSION }

    assert_equal [ [ 1, "text" ], [ 2, "email" ], [ 3, "email" ], [ 4, "email" ] ], @connection.select_rows("SELECT id, when_missed FROM users ORDER BY id")
  end

  test "a new person is on email, and nothing but app, text or email is kept" do
    run_migrations { it == VERSION }
    person 1
    assert_equal "email", @connection.select_value("SELECT when_missed FROM users WHERE id = 1")
    assert_raises(ActiveRecord::StatementInvalid) { @connection.execute("UPDATE users SET when_missed = 'fax' WHERE id = 1") }
    assert_raises(ActiveRecord::StatementInvalid) { @connection.execute("UPDATE users SET when_missed = NULL WHERE id = 1") }
    assert_equal "email", @connection.select_value("SELECT when_missed FROM users WHERE id = 1")
  end

  private
    def person(id)
      @connection.execute("INSERT INTO users (id, oidc_sub, name, email, created_at, updated_at) VALUES " \
        "(#{id}, 'sub-#{id}', 'P#{id}', 'p#{id}@example.test', '#{MADE}', '#{MADE}')")
    end

    def workspace(id, owner:, members: [])
      @connection.execute("INSERT INTO workspaces (id, name, personal, created_at, updated_at) VALUES (#{id}, 'W#{id}', 0, '#{MADE}', '#{MADE}')")
      { owner => "owner" }.merge(members.index_with("member")).each do |user_id, role|
        @connection.execute("INSERT INTO workspace_memberships (workspace_id, user_id, role, created_at, updated_at) VALUES " \
          "(#{id}, #{user_id}, '#{role}', '#{MADE}', '#{MADE}')")
      end
    end

    def agent(id, workspace:, texts_approvals:)
      @connection.execute("INSERT INTO agents (id, user_id, workspace_id, name, instructions, model, email_name, texts_approvals, created_at, updated_at) VALUES " \
        "(#{id}, 1, #{workspace}, 'A#{id}', 'Help.', 'm', 'a#{id}', #{@connection.quote(texts_approvals)}, '#{MADE}', '#{MADE}')")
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
