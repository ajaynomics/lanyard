require "test_helper"
require "net/imap"
require_relative "../test_helpers/email_test_helper"

# A momentary SQLite write-lock wait on primary (SQLite3::BusyException, wrapped
# by Rails as ActiveRecord::StatementTimeout) is ridden out by CatchAllFetchJob's
# PollingOutage without advancing the box's place, so the next minute's read picks
# up the message losslessly; if stalled past STALL_AFTER while busy, it reports
# reason "busy". Past PollingOutage::FOR it still fails loudly, and a PostgreSQL
# lock/statement timeout fails at once with no ride-out.
class CatchAllFetchJobBusyLockTest < ActiveJob::TestCase
  include EmailTestHelper

  # Transactional tests hold a transaction on primary, which prevents opening a
  # real second writer lock against the same database.
  self.use_transactional_tests = false

  class FakeBox
    def initialize(messages, validity) = (@messages, @validity = messages, validity)
    def login(_user, _password) = nil
    def examine(_mailbox) = nil
    def responses(name) = yield(name == "UIDVALIDITY" ? [ @validity ] : [])
    def disconnect = nil

    def uid_search(keys)
      from = keys.last.to_i
      @messages.keys.select { it >= from }.presence || [ @messages.keys.max ].compact
    end

    def uid_fetch(uids, _part) = uids.map { Struct.new(:attr).new({ "UID" => it, "BODY[]" => @messages.fetch(it) }) }
  end

  setup do
    install_email_settings
    @original_new = Net::IMAP.method(:new)
    @original_cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    @created_emails = []
  end

  teardown do
    @created_emails.each { it.raw_email.purge if it.raw_email.attached?; it.destroy! }
    MailboxPlace.delete_all
    Net::IMAP.define_singleton_method(:new, @original_new)
    remove_email_settings
    Rails.cache = @original_cache
  end

  test "a real write lock on primary is ridden out on SQLite (reporting busy on stall) and fails at once on PostgreSQL" do
    open_box({ 3 => raw_mail("busy-lock-1") }, validity: 7)
    t0 = Time.utc(2026, 12, 11, 19, 0, 0)

    if ActiveRecord::Base.connection.adapter_name == "SQLite"
      with_sqlite_write_lock_held do
        travel_to(t0) do
          Rails.cache.write(CatchAllFetchJob::LAST_PICKUP_KEY, t0)
          assert_no_difference -> { ActionMailbox::InboundEmail.count } do
            assert_nothing_raised { CatchAllFetchJob.perform_now }
          end
          assert_equal t0, Rails.cache.read("polling_outage/catch_all_fetch")
          assert_nil CatchAllFetchJob.place
        end

        travel_to(t0 + PollingOutage::FOR - 1.second) do
          assert_nothing_raised { CatchAllFetchJob.perform_now }
        end

        travel_to(t0 + PollingOutage::FOR) do
          report = assert_error_reported(ActiveRecord::StatementTimeout) { CatchAllFetchJob.perform_now }
          assert_kind_of SQLite3::BusyException, report.error.cause
          assert_no_error_reported { CatchAllFetchJob.perform_now }
        end

        # Past STALL_AFTER while still riding out a busy lock, check_stall reports reason "busy".
        travel_to(t0 + CatchAllFetchJob::STALL_AFTER) do
          Rails.cache.delete("polling_outage/catch_all_fetch")
          report = assert_error_reported(CatchAllFetchJob::Stalled) { CatchAllFetchJob.perform_now }
          assert_equal "busy", report.context[:reason]
        end
      end

      # Lock released: next read picks up the waiting message losslessly and clears the outage.
      travel_to(t0 + CatchAllFetchJob::STALL_AFTER + 1.minute) do
        assert_difference -> { ActionMailbox::InboundEmail.count }, 1 do
          CatchAllFetchJob.perform_now
        end
        @created_emails << ActionMailbox::InboundEmail.order(:id).last
        assert_equal [ 7, 3 ], CatchAllFetchJob.place
        assert_nil Rails.cache.read("polling_outage/catch_all_fetch")
      end
    else
      with_postgresql_table_lock_held do
        error = assert_raises(ActiveRecord::QueryCanceled) { CatchAllFetchJob.perform_now }
        assert_kind_of PG::QueryCanceled, error.cause
        assert_nil Rails.cache.read("polling_outage/catch_all_fetch")
      end
    end
  end

  test "a non-SQLite StatementTimeout (such as PostgreSQL query timeout) raises at once on any adapter" do
    open_box({ 3 => raw_mail("pg-timeout") }, validity: 7)
    original = ActionMailbox::InboundEmail.method(:create_and_extract_message_id!)
    ActionMailbox::InboundEmail.define_singleton_method(:create_and_extract_message_id!) do |*|
      raise ActiveRecord::StatementTimeout, "PG::QueryCanceled: ERROR: canceling statement due to statement timeout"
    end

    assert_raises(ActiveRecord::StatementTimeout) { CatchAllFetchJob.perform_now }
    assert_nil Rails.cache.read("polling_outage/catch_all_fetch")
  ensure
    ActionMailbox::InboundEmail.define_singleton_method(:create_and_extract_message_id!, original) if original
  end

  private
    def open_box(messages, validity:)
      box = FakeBox.new(messages, validity)
      Net::IMAP.define_singleton_method(:new) { |*, **| box }
    end

    def raw_mail(id)
      Mail.new(
        from: "sender@example.test",
        to: "travel@agents.example.test",
        subject: id,
        body: id,
        message_id: "<#{id}@example.test>",
        date: Time.utc(2026, 12, 11)
      ).to_s
    end

    # Opens a real second SQLite connection and holds BEGIN IMMEDIATE on primary,
    # disabling primary's busy wait so SQLite raises SQLite3::BusyException immediately
    # with no sleeps.
    def with_sqlite_write_lock_held
      path = ActiveRecord::Base.connection_db_config.database
      holder = SQLite3::Database.new(path)
      holder.execute("BEGIN IMMEDIATE")
      ActiveRecord::Base.connection.raw_connection.busy_timeout = 0
      yield
    ensure
      holder.execute("ROLLBACK") if holder&.transaction_active?
      holder&.close
      ActiveRecord::Base.connection.reconnect!
    end

    # Opens a real second PostgreSQL connection holding a write-blocking lock on
    # active_storage_blobs while setting a short statement_timeout on primary so
    # INSERT raises a real PG::QueryCanceled / ActiveRecord::StatementTimeout.
    def with_postgresql_table_lock_held
      conninfo = ActiveRecord::Base.connection.raw_connection.conninfo_hash.compact
      holder = PG.connect(conninfo)
      holder.exec("BEGIN")
      holder.exec("LOCK TABLE active_storage_blobs IN SHARE ROW EXCLUSIVE MODE")
      ActiveRecord::Base.connection.execute("SET statement_timeout = '20ms'")
      yield
    ensure
      begin
        ActiveRecord::Base.connection.execute("SET statement_timeout = DEFAULT")
      ensure
        if holder && !holder.finished?
          holder.exec("ROLLBACK") unless holder.transaction_status == PG::PQTRANS_IDLE
          holder.close
        end
      end
    end
end
