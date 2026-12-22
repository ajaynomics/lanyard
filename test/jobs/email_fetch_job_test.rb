require "test_helper"
require "net/imap"
require_relative "../test_helpers/email_test_helper"

class EmailFetchJobTest < ActiveJob::TestCase
  include EmailTestHelper

  # A catch-all box as Net::IMAP shows it: numbered messages and its UIDVALIDITY.
  class FakeBox
    attr_reader :searches, :logins

    def initialize(messages, validity) = (@messages, @validity, @searches, @logins = messages, validity, [], [])
    def login(user, password) = @logins << [ user, password ]
    def examine(_mailbox) = nil
    def responses(name) = yield(name == "UIDVALIDITY" ? [ @validity ] : [])
    def disconnect = nil

    # "n:*" always includes the newest message, even below n, as IMAP does.
    def uid_search(keys)
      @searches << keys
      from = keys.last.to_i
      @messages.keys.select { it >= from }.presence || [ @messages.keys.max ].compact
    end

    def uid_fetch(uids, _part) = uids.map { Struct.new(:attr).new({ "UID" => it, "BODY[]" => @messages.fetch(it) }) }
  end

  setup do
    install_email_settings
    @original_new = Net::IMAP.method(:new)
    # The test environment's cache keeps nothing; production's does.
    @original_cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
  end

  teardown do
    Net::IMAP.define_singleton_method(:new, @original_new)
    remove_email_settings
    Rails.cache = @original_cache
  end

  test "new mail goes to Action Mailbox once; the next run starts after the last message, and a renumbered box from the start" do
    box = open_box({ 3 => raw_mail("one"), 5 => raw_mail("two") }, validity: 7)
    assert_difference -> { ActionMailbox::InboundEmail.count }, 2 do
      read_the_box
    end
    assert_equal [ [ "catchall", "synthetic" ] ], box.logins

    assert_no_difference -> { ActionMailbox::InboundEmail.count } do
      read_the_box
    end
    assert_equal [ "UID", "6:*" ], box.searches.last

    box = open_box({ 1 => raw_mail("one"), 2 => raw_mail("three") }, validity: 8)
    assert_difference -> { ActionMailbox::InboundEmail.count }, 1 do
      read_the_box
    end
    assert_equal [ "UID", "1:*" ], box.searches.last
  end

  # Lanyard, GlitchTip 2544: its PostgreSQL move started with an empty cache, so the box was read again from its
  # first message. Mail Action Mailbox had let go of 30 days on (ActionMailbox::IncinerationJob) came in again
  # and went to agents that had it a month before. Where the box was read to outlives the cache.
  test "a cleared cache never reads the box from its start again, nor takes again an old message Action Mailbox let go of" do
    open_box({ 3 => raw_mail("november"), 5 => raw_mail("seen") }, validity: 7)
    read_the_box
    ActionMailbox::InboundEmail.find_by!(message_id: "november@example.com").destroy!

    Rails.cache.clear
    box = open_box({ 3 => raw_mail("november"), 5 => raw_mail("seen"), 6 => raw_mail("new") }, validity: 7)
    assert_difference -> { ActionMailbox::InboundEmail.count }, 1 do
      read_the_box
    end
    assert_equal [ "UID", "6:*" ], box.searches.last, "read strictly after the last message taken, never from UID 0"
    assert ActionMailbox::InboundEmail.exists?(message_id: "new@example.com")
    assert_not ActionMailbox::InboundEmail.exists?(message_id: "november@example.com")
  end

  # A release before kept the box's place in the cache alone: the next read takes it over and starts after it.
  test "a place kept in the cache by a release before is taken over, never read from the start" do
    Rails.cache.write(CatchAllFetchJob::LEGACY_LAST_UID_KEY, [ 7, 5 ])
    box = open_box({ 3 => raw_mail("one"), 5 => raw_mail("two"), 6 => raw_mail("three") }, validity: 7)
    assert_difference -> { ActionMailbox::InboundEmail.count }, 1 do
      read_the_box
    end
    assert_equal [ "UID", "6:*" ], box.searches.last
    assert_equal [ 7, 6 ], MailboxPlace.of(MailboxPlace::CATCH_ALL)
  end

  test "the minute queues one read of the catch-all box, on the mail queue, where the sweeps are not ahead of it" do
    open_box({ 3 => raw_mail("one") }, validity: 7)
    assert_enqueued_with(job: CatchAllFetchJob, queue: "mail") { EmailFetchJob.perform_now }
    assert_equal "mail", EmailFetchJob.new.queue_name
  end

  test "without a mailbox to read it does nothing" do
    with_setting(:mail, :imap_address, nil) do
      Net::IMAP.define_singleton_method(:new) { |*| raise "no connection expected" }
      assert_no_difference(-> { ActionMailbox::InboundEmail.count }) { read_the_box }
    end
  end

  test "a mail server out of reach is logged and read again the next minute; past PollingOutage::FOR it reports once, then clears on recovery" do
    freeze_time do
      out_of_reach
      assert_nothing_raised { CatchAllFetchJob.perform_now }
      travel PollingOutage::FOR - 1.second
      assert_nothing_raised { CatchAllFetchJob.perform_now }
      travel 1.second
      assert_error_reported(Net::OpenTimeout) { CatchAllFetchJob.perform_now }
      assert_no_error_reported { CatchAllFetchJob.perform_now }

      open_box({ 3 => raw_mail("one") }, validity: 7)
      assert_difference(-> { ActionMailbox::InboundEmail.count }, 1) { CatchAllFetchJob.perform_now }
      out_of_reach
      assert_no_error_reported { CatchAllFetchJob.perform_now }
    end
  end

  test "a server BYE inside PollingOutage::FOR is logged and not reported, then reported once after the window" do
    freeze_time do
      server_bye
      log = StringIO.new
      with_logger(ActiveSupport::Logger.new(log)) do
        assert_no_error_reported { assert_nothing_raised { CatchAllFetchJob.perform_now } }
      end
      assert_includes log.string, "polling_outage/catch_all_fetch"
      assert_includes log.string, "Net::IMAP::ByeResponseError"

      travel PollingOutage::FOR - 1.second
      assert_no_error_reported { CatchAllFetchJob.perform_now }

      travel 1.second
      assert_error_reported(Net::IMAP::ByeResponseError) { CatchAllFetchJob.perform_now }
      assert_no_error_reported { CatchAllFetchJob.perform_now }
    end
  end

  test "check_stall treats a server BYE while checking unread mail as unreachable instead of raising" do
    t0 = Time.utc(2026, 12, 9, 12, 0, 0)
    travel_to(t0) do
      open_box({ 3 => raw_mail("one") }, validity: 7)
      read_the_box
    end

    server_bye
    travel_to(t0 + 15.minutes) do
      report = assert_error_reported(CatchAllFetchJob::Stalled) { CatchAllFetchJob.check_stall }
      assert_equal "Net::IMAP::ByeResponseError", report.context[:reason]
    end
  end

  test "any other failure fails the read at once" do
    Net::IMAP.define_singleton_method(:new) { |*, **| raise ArgumentError, "a bug" }
    assert_raises(ArgumentError) { CatchAllFetchJob.perform_now }
  end

  test "going 15 minutes without picking up mail while unread mail waits reports one error to GlitchTip, and clears on recovery" do
    t0 = Time.utc(2026, 12, 9, 12, 0, 0)
    travel_to(t0) do
      open_box({ 3 => raw_mail("one") }, validity: 7)
      read_the_box
    end

    # Unread mail arrives while CatchAllFetchJob is discarded on concurrency conflict (never runs).
    box = open_box({ 3 => raw_mail("one"), 4 => raw_mail("secret-body-never-logged") }, validity: 7)

    travel_to(t0 + 14.minutes + 59.seconds) do
      assert_no_error_reported { EmailFetchJob.perform_now }
    end

    log = StringIO.new
    report = travel_to(t0 + 15.minutes) do
      with_logger(ActiveSupport::Logger.new(log)) do
        assert_error_reported(CatchAllFetchJob::Stalled) { EmailFetchJob.perform_now }
      end
    end
    assert_equal 3, report.context[:after_uid]
    assert_equal t0.iso8601, report.context[:last_pickup_at]
    assert_no_match(/secret-body-never-logged/, report.inspect + log.string)

    # Still stalled a minute later: reported only once per stall, and the box isn't asked again.
    asked = box.searches.size
    travel_to(t0 + 16.minutes) do
      assert_no_error_reported { EmailFetchJob.perform_now }
    end
    assert_equal asked, box.searches.size

    # Once a pickup succeeds, a later 15-minute stall with new unread mail reports again.
    t1 = t0 + 17.minutes
    travel_to(t1) do
      assert_difference(-> { ActionMailbox::InboundEmail.count }, 1) { read_the_box }
    end

    open_box({ 3 => raw_mail("one"), 4 => raw_mail("two"), 5 => raw_mail("three") }, validity: 7)
    travel_to(t1 + 14.minutes + 59.seconds) do
      assert_no_error_reported { EmailFetchJob.perform_now }
    end
    travel_to(t1 + 15.minutes) do
      assert_error_reported(CatchAllFetchJob::Stalled) { EmailFetchJob.perform_now }
    end
  end

  test "a box out of reach when the stall is checked is reported as an error naming why, from the box's start once its place is lost" do
    t0 = Time.utc(2026, 12, 9, 12, 0, 0)
    travel_to(t0) do
      open_box({ 3 => raw_mail("one") }, validity: 7)
      read_the_box
    end

    out_of_reach
    MailboxPlace.delete_all
    report = travel_to(t0 + 15.minutes) do
      assert_error_reported(CatchAllFetchJob::Stalled) { EmailFetchJob.perform_now }
    end
    assert_equal :error, report.severity
    assert_equal "Net::OpenTimeout", report.context[:reason]
    assert_equal 0, report.context[:after_uid]
  end

  test "going 15 minutes without picking up mail stays quiet when no unread mail waits" do
    t0 = Time.utc(2026, 12, 9, 12, 0, 0)
    travel_to(t0) do
      open_box({ 3 => raw_mail("one") }, validity: 7)
      read_the_box
    end

    travel_to(t0 + 20.minutes) do
      assert_no_error_reported { EmailFetchJob.perform_now }
    end
  end

  test "PollingOutage swallowing transient errors cannot hide a 15-minute catch-all stall" do
    t0 = Time.utc(2026, 12, 9, 12, 0, 0)
    travel_to(t0) do
      open_box({ 3 => raw_mail("one") }, validity: 7)
      read_the_box
    end

    out_of_reach
    # Even if PollingOutage's own cache key was lost/reset so it rides out the timeout,
    # 15 minutes without a successful pickup still reports Stalled.
    travel_to(t0 + 15.minutes) do
      Rails.cache.delete("polling_outage/catch_all_fetch")
      report = assert_error_reported(CatchAllFetchJob::Stalled) { CatchAllFetchJob.perform_now }
      assert_equal "out_of_reach", report.context[:reason]
    end
  end

  test "evicting only the pickup clock still reports a stall on the next tick using the last inbound email" do
    t0 = Time.utc(2026, 12, 9, 12, 0, 0)
    travel_to(t0 - 1.hour) do
      open_box({ 2 => raw_mail("older") }, validity: 7)
      read_the_box
    end
    travel_to(t0) do
      open_box({ 2 => raw_mail("older"), 3 => raw_mail("one") }, validity: 7)
      read_the_box
    end

    open_box({ 2 => raw_mail("older"), 3 => raw_mail("one"), 4 => raw_mail("waiting") }, validity: 7)
    Rails.cache.delete(CatchAllFetchJob::LAST_PICKUP_KEY)

    travel_to(t0 + 10.minutes) do
      assert_no_error_reported { EmailFetchJob.perform_now }
    end

    report = travel_to(t0 + 20.minutes) do
      assert_error_reported(CatchAllFetchJob::Stalled) { EmailFetchJob.perform_now }
    end
    assert_equal 3, report.context[:after_uid]
    assert_equal t0.iso8601, report.context[:last_pickup_at]
  end

  test "a full cache clear does not false-positive on historical mail before CatchAllFetchJob runs" do
    t0 = Time.utc(2026, 12, 9, 12, 0, 0)
    travel_to(t0) do
      open_box({ 3 => raw_mail("one") }, validity: 7)
      read_the_box
    end

    Rails.cache.clear
    travel_to(t0 + 20.minutes) do
      assert_no_error_reported { EmailFetchJob.perform_now }
    end
  end

  private
    def with_logger(logger)
      previous, Rails.logger = Rails.logger, logger
      yield
    ensure
      Rails.logger = previous
    end
    def out_of_reach = Net::IMAP.define_singleton_method(:new) { |*, **| raise Net::OpenTimeout, "execution expired" }

    def server_bye
      bye = Net::IMAP::TaggedResponse.new(nil, "BYE", Net::IMAP::ResponseText.new(nil, "Server shutting down"), "* BYE Server shutting down\r\n")
      Net::IMAP.define_singleton_method(:new) { |*, **| raise Net::IMAP::ByeResponseError.new(bye) }
    end

    def open_box(messages, validity:)
      FakeBox.new(messages, validity).tap { |box| Net::IMAP.define_singleton_method(:new) { |*, **| box } }
    end

    # The minute's run queues the read; the read is its own job (#262).
    def read_the_box = perform_enqueued_jobs(only: CatchAllFetchJob) { EmailFetchJob.perform_now }

    def raw_mail(id) = Mail.new(from: "a@example.com", to: "travel@agents.example", subject: id, body: id, message_id: "<#{id}@example.com>", date: Time.utc(2026, 11, 8)).to_s
end
