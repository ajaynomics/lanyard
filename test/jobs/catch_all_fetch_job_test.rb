require "test_helper"
require "net/imap"
require_relative "../test_helpers/email_test_helper"

# CatchAllFetchJob skips messages whose IMAP body stays nil/empty after retry,
# logs and reports EmptyMessage by class without message content, advances
# the box's place (MailboxPlace), and continues to subsequent mail.
class CatchAllFetchJobTest < ActiveJob::TestCase
  include EmailTestHelper

  class FakeBox
    attr_reader :fetched

    def initialize(responses_by_uid, validity: 7)
      @responses, @validity, @fetched = responses_by_uid, validity, []
    end

    def login(_user, _password) = nil
    def examine(_folder) = nil
    def disconnect = nil

    def responses(name)
      yield({ "UIDVALIDITY" => [ @validity ] }.fetch(name, []))
    end

    def uid_search(_keys) = @responses.keys.sort

    def uid_fetch(uids, part)
      @fetched << [ uids, part ]
      Array(uids).flat_map do |uid|
        entries = @responses.fetch(uid)
        (entries.is_a?(Array) ? entries : [ entries ]).map { Struct.new(:attr).new(it) }
      end
    end
  end

  setup do
    install_email_settings
    @original_new = Net::IMAP.method(:new)
    @previous_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    MailboxPlace.move!(MailboxPlace::CATCH_ALL, 7, 2)
  end

  teardown do
    Net::IMAP.define_singleton_method(:new, @original_new)
    Rails.cache = @previous_cache
    remove_email_settings
  end

  test "flags-only response twice skips, reports CatchAllFetchJob::EmptyMessage with uid, advances the box's place, and delivers later mail" do
    box = FakeBox.new({
      3 => { "UID" => 3, "FLAGS" => [ :Seen ] },
      4 => { "UID" => 4, "BODY[]" => raw_mail("after", to: "maya@agents.example") }
    })
    Net::IMAP.define_singleton_method(:new) { |*, **| box }

    report = nil
    log = capture_log do
      report = assert_error_reported(CatchAllFetchJob::EmptyMessage) do
        assert_nothing_raised { CatchAllFetchJob.perform_now }
      end
    end

    assert_equal [ 7, 4 ], CatchAllFetchJob.place
    assert_equal 1, ActionMailbox::InboundEmail.count
    assert_equal "after@mail.example.test", ActionMailbox::InboundEmail.last.message_id
    assert_match(/CatchAllFetchJob::EmptyMessage/, log)
    assert_match(/UID 3/, log)
    assert_equal({ uid: 3 }, report.context.except(:rails, :job))
  end

  private
    def capture_log
      io = StringIO.new
      logger = ActiveSupport::Logger.new(io)
      Rails.logger.broadcast_to(logger)
      yield
      io.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end

    def raw_mail(id, to:)
      Mail.new(from: "sender@mail.example.test", to: to, subject: id, body: "Body of #{id}", message_id: "<#{id}@mail.example.test>").to_s
    end
end
