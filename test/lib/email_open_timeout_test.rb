require "test_helper"
require "socket"
require_relative "../test_helpers/email_test_helper"

# When opening the IMAP TCP connection times out (Errno::ETIMEDOUT, as
# net-imap raises Net::OpenTimeout in Net::IMAP#tcp_socket), DurableAssistants::Email
# names the server's role (IMAP) instead of the host or port, drops the raw
# cause, and surfaces loudly through CatchAllFetchJob instead of hanging.
class EmailOpenTimeoutTest < ActiveJob::TestCase
  include EmailTestHelper

  HOST = "imap.example.test"
  PORT = 993

  setup { @original_cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new }

  teardown do
    Rails.cache = @original_cache
    remove_email_settings
  end

  test "fetch raises Net::OpenTimeout naming IMAP, not the address, with cause cleared" do
    mailbox = DurableAssistants::Email::Mailbox.new(host: HOST, port: PORT, user_name: "desk@example.test", password: "synthetic")
    error = with_timed_out_tcp(HOST) do |timeouts|
      assert_raises(Net::OpenTimeout) do
        DurableAssistants::Email.fetch(after: 0, validity: nil, mailbox: mailbox) { flunk "should not yield" }
      end.tap { assert_equal [ DurableAssistants::Email::OPEN_TIMEOUT ], timeouts }
    end

    assert_match(/\bIMAP\b/, error.message)
    assert_not_includes error.message, HOST
    assert_not_includes error.message, PORT.to_s
    assert_nil error.cause
  end

  test "listen raises Net::OpenTimeout naming IMAP, not the address, with cause cleared" do
    mailbox = DurableAssistants::Email::Mailbox.new(host: HOST, port: PORT, user_name: "desk@example.test", password: "synthetic")
    error = with_timed_out_tcp(HOST) do |timeouts|
      assert_raises(Net::OpenTimeout) { DurableAssistants::Email.listen(mailbox) }
        .tap { assert_equal [ DurableAssistants::Email::OPEN_TIMEOUT ], timeouts }
    end

    assert_match(/\bIMAP\b/, error.message)
    assert_not_includes error.message, HOST
    assert_not_includes error.message, PORT.to_s
    assert_nil error.cause
  end

  test "CatchAllFetchJob logs the timeout and reports once naming IMAP rather than the address" do
    install_email_settings
    freeze_time do
      with_setting(:mail, :imap_address, HOST) do
        with_setting(:mail, :imap_port, PORT) do
          with_timed_out_tcp(HOST) do |timeouts|
            log = capture_log { assert_no_error_reported { CatchAllFetchJob.perform_now } }
            assert_match(/polling_outage\/catch_all_fetch: Net::OpenTimeout/, log)
            assert_not_includes log, HOST

            travel PollingOutage::FOR
            error = assert_error_reported(Net::OpenTimeout) { CatchAllFetchJob.perform_now }.error
            assert_match(/\bIMAP\b/, error.message)
            assert_not_includes error.message, HOST
            assert_not_includes error.message, PORT.to_s
            assert_nil error.cause
            assert_equal [ DurableAssistants::Email::OPEN_TIMEOUT, DurableAssistants::Email::OPEN_TIMEOUT ], timeouts
          end
        end
      end
    end
  end

  private
    def with_timed_out_tcp(expected_host)
      original = Socket.method(:tcp)
      timeouts = []
      Socket.define_singleton_method(:tcp) do |host, port, *rest, **options|
        if host == expected_host
          timeouts << options[:connect_timeout]
          raise Errno::ETIMEDOUT
        end
        original.call(host, port, *rest, **options)
      end
      yield timeouts
    ensure
      Socket.define_singleton_method(:tcp, original)
    end

    def capture_log
      io = StringIO.new
      logger = ActiveSupport::Logger.new(io)
      Rails.logger.broadcast_to(logger)
      yield
      io.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end
end
