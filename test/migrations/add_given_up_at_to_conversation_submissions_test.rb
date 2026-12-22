require "test_helper"
require "tmpdir"

# 20261215023000: a send marked answered with no one to answer (no
# answer_back) was only given up, so its stamp moves to given_up_at. acn.test
# row 142 is one. A sender who was answered keeps it. Run on a database of
# its own built by the migrations before it.
class AddGivenUpAtToConversationSubmissionsMigrationTest < ActiveSupport::TestCase
  VERSION = 20261215023000
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("given-up")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "a stamp with no one to answer moves to given_up_at, to the microsecond; every other row keeps its own" do
    at = "2026-12-13 02:29:09.123456"
    @connection.execute("PRAGMA foreign_keys = OFF") # submissions alone; their threads don't matter here
    @connection.execute("INSERT INTO conversation_submissions " \
      "(id, conversation_id, request_id, input_digest, payload_digest, definition_digest, answer_back, answered_back_at, accepted_at, created_at, updated_at) VALUES " \
      "(142, 1, 'web-1', 'd', 'd', 'd', NULL, '#{at}', NULL, '#{at}', '#{at}'), " \
      "(143, 1, 'text-1', 'd', 'd', 'd', '{\"via\":\"Text\",\"to\":\"4165550199\"}', '#{at}', NULL, '#{at}', '#{at}'), " \
      "(144, 1, 'web-2', 'd', 'd', 'd', NULL, NULL, NULL, '#{at}', '#{at}'), " \
      "(145, 1, 'mail-1', 'd', 'd', 'd', '{\"via\":\"Email\",\"to\":\"maya@example.test\"}', '#{at}', NULL, '#{at}', '#{at}'), " \
      "(146, 1, 'web-3', 'd', 'd', 'd', NULL, NULL, '#{at}', '#{at}', '#{at}')")

    run_migrations { it == VERSION }

    rows = @connection.select_rows("SELECT id, answered_back_at, given_up_at, accepted_at FROM conversation_submissions ORDER BY id")
      .map { |row| row.map { it.is_a?(Integer) ? it : it&.to_s } }
    # Moved; answered by text; unclaimed; answered by email; accepted and not yet answered.
    assert_equal [ [ 142, nil, at, nil ], [ 143, at, nil, nil ], [ 144, nil, nil, nil ], [ 145, at, nil, nil ], [ 146, nil, nil, at ] ], rows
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
