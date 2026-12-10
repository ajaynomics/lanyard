require "test_helper"
require "tmpdir"

# 20261207450000 once sealed the bodies written as plaintext before, in one
# write that would lock a large install for minutes at boot. It now leaves
# every row as it was and enqueues nothing: a job enqueued at boot was taken
# by the old release's worker during the rollover, which had no such class,
# and failed (Lanyard, 7 Dec 2026). The sealing is recurring.yml's. Run on a
# database of its own built by the migrations before it.
class SealContentBodiesMigrationTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  VERSION = 20261207450000
  MADE = "2026-12-01T10:00:00Z"
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("seal-content")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
    insert "users", id: 1, oidc_sub: "sub-1", name: "P1", email: "p1@example.com"
    insert "workspaces", id: 1, name: "W1", personal: false
    insert "agents", id: 1, user_id: 1, workspace_id: 1, name: "A1", instructions: "Help.", model: "m", email_name: "a1"
    insert "conversations", id: 1, user_id: 1, agent_id: 1, request_id: "thread", listed_at: MADE
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "leaves message, note and Telegram rows as they were, and enqueues nothing" do
    message_row 1, content: "[Concourse mail from example/desk] Hello", thinking: "They said hello.", calls: [ { "text" => "Read" } ].to_json, sender: "Sam"
    insert "notes", id: 1, agent_id: 1, key: "lunch", body: "Sam likes noon"
    insert "telegram_bots", id: 1, agent_id: 1, vault_entry: "telegram", webhook_secret: "made-up"
    insert "telegram_messages", id: 1, telegram_bot_id: 1, chat_id: -1, message_id: 1, sender: "Kim", text: "Running late", sent_at: MADE
    before = stored

    run_migrations { it == VERSION }

    assert_equal before, stored
    assert_equal [ [ "[Concourse mail from example/desk] Hello", nil, nil ] ], @connection.select_rows("SELECT content, list_preview, concourse_mail FROM messages")
    assert_no_enqueued_jobs
  end

  private
    def message_row(id, role: "user", **columns)
      insert "messages", id: id, conversation_id: 1, entry_key: id.to_s, entry_id: id, role: role, **columns
    end

    def insert(table, **values)
      values = { created_at: MADE, updated_at: MADE }.merge(values)
      values.delete(:updated_at) if table.in?(%w[ messages telegram_messages ])
      @connection.execute("INSERT INTO #{table} (#{values.keys.join(", ")}) VALUES (#{values.values.map { @connection.quote(it) }.join(", ")})")
    end

    def stored
      { "messages" => "content, thinking, calls, sender, list_preview, concourse_mail", "notes" => "key, body", "telegram_messages" => "sender, text" }
        .to_h { |table, columns| [ table, @connection.select_rows("SELECT #{columns} FROM #{table} ORDER BY id") ] }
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
