require "test_helper"
require "tmpdir"

# 20261215190001 records each cell confirmed before the texting consent box as
# having agreed to texts when its code was confirmed (texts_agreed_at = confirmed_at):
# confirming a texted code was how a person asked for texts until now. A cell
# never confirmed stays unagreed, and so does a cell that texted STOP to any
# agent (Agent#texts_stopped?): a STOP takes back the agreement. A cell's number is plain as this release writes it, or sealed as
# a sealing release wrote it (ContentEncryptor), so the match is made on the read
# number, in Ruby. Run on a database of its own built by the migrations before it.
class BackfillApprovalPhonesTextsAgreedAtMigrationTest < ActiveSupport::TestCase
  VERSION = 20261215190001
  MADE = "2026-12-01T10:00:00Z"
  CONFIRMED = "2026-12-10 15:30:00"
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    @verbose, ActiveRecord::Migration.verbose = ActiveRecord::Migration.verbose, false
    @directory = Dir.mktmpdir("texts-agreed-at")
    Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "scratch.sqlite3"))
    @connection = Scratch.lease_connection
    run_migrations { it < VERSION }
    [ 1, 2, 3, 4 ].each { |id| person(id); workspace(id) }
    agent 1
    agent 2
    agent 3, stopped: [ "6045550188", "6045550103" ]
    agent 4, stopped: [ "6045550104" ]
  end

  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
    ActiveRecord::Migration.verbose = @verbose
  end

  test "a confirmed cell agreed to texts when it was confirmed; an unconfirmed one, or one that texted STOP, has not agreed" do
    phone 1, confirmed_at: CONFIRMED
    phone 2, confirmed_at: nil
    phone 3, confirmed_at: CONFIRMED, sealed: true
    phone 4, confirmed_at: CONFIRMED
    assert_not_equal "6045550103", @connection.select_value("SELECT number FROM approval_phones WHERE id = 3"), "cell 3 is stored sealed"

    run_migrations { it == VERSION }

    rows = @connection.select_rows("SELECT id, texts_agreed_at FROM approval_phones ORDER BY id")
    assert_equal 4, rows.size
    assert_equal [ [ 1, CONFIRMED ], [ 2, nil ], [ 3, nil ], [ 4, nil ] ], rows.map { |id, at| [ id, at&.then { Time.zone.parse(it).utc.strftime("%F %T") } ] }
  end

  private
    def person(id)
      @connection.execute("INSERT INTO users (id, oidc_sub, name, email, created_at, updated_at) VALUES " \
        "(#{id}, 'sub-#{id}', 'P#{id}', 'p#{id}@example.test', '#{MADE}', '#{MADE}')")
    end

    def workspace(id)
      @connection.execute("INSERT INTO workspaces (id, name, personal, created_at, updated_at) VALUES (#{id}, 'W#{id}', 0, '#{MADE}', '#{MADE}')")
    end

    def agent(id, stopped: [])
      @connection.execute("INSERT INTO agents (id, user_id, workspace_id, name, instructions, model, email_name, texts_stopped, created_at, updated_at) VALUES " \
        "(#{id}, #{id}, #{id}, 'A#{id}', 'Help.', 'm', 'a#{id}', #{@connection.quote(stopped.to_json)}, '#{MADE}', '#{MADE}')")
    end

    # Plain, as this release writes a number, or sealed as a sealing release did.
    def phone(id, confirmed_at:, sealed: false)
      number = "604555010#{id}"
      number = ActiveRecord::Encryption::Encryptor.new.encrypt(number, cipher_options: { deterministic: true },
        key_provider: ActiveRecord::Encryption::DeterministicKeyProvider.new(ActiveRecord::Encryption.config.deterministic_key)) if sealed
      @connection.execute("INSERT INTO approval_phones (id, user_id, agent_id, number, confirmed_at, created_at, updated_at) VALUES " \
        "(#{id}, #{id}, #{id}, #{@connection.quote(number)}, #{@connection.quote(confirmed_at)}, '#{MADE}', '#{MADE}')")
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
