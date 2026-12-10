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

  test "a mail server out of reach is logged and read again the next minute; only five minutes of it in a row fails the read, and a read that works starts again" do
    out_of_reach
    assert_nothing_raised { CatchAllFetchJob.perform_now }
    travel PollingOutage::FOR - 1.second
    assert_nothing_raised { CatchAllFetchJob.perform_now }
    travel 1.second
    assert_raises(Net::OpenTimeout) { CatchAllFetchJob.perform_now }

    open_box({ 3 => raw_mail("one") }, validity: 7)
    assert_difference(-> { ActionMailbox::InboundEmail.count }, 1) { CatchAllFetchJob.perform_now }
    out_of_reach
    assert_nothing_raised { CatchAllFetchJob.perform_now }
  end

  test "any other failure fails the read at once" do
    Net::IMAP.define_singleton_method(:new) { |*, **| raise ArgumentError, "a bug" }
    assert_raises(ArgumentError) { CatchAllFetchJob.perform_now }
  end

  private
    def out_of_reach = Net::IMAP.define_singleton_method(:new) { |*, **| raise Net::OpenTimeout, "execution expired" }

    def open_box(messages, validity:)
      FakeBox.new(messages, validity).tap { |box| Net::IMAP.define_singleton_method(:new) { |*, **| box } }
    end

    # The minute's run queues the read; the read is its own job (#262).
    def read_the_box = perform_enqueued_jobs(only: CatchAllFetchJob) { EmailFetchJob.perform_now }

    def raw_mail(id) = Mail.new(from: "a@example.com", to: "travel@agents.example", subject: id, body: id, message_id: "<#{id}@example.com>", date: Time.utc(2026, 11, 8)).to_s
end
