require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/push_test_helper"

class TextReceiveJobTest < ActiveSupport::TestCase
  include AgentTestHelper
  include VoipmsTestHelper
  include PushTestHelper
  include ActiveJob::TestHelper

  FROM = "+12125550100"
  TO = "+14165550123"
  BODY = "Confidential verification 774411"

  setup do
    install_voipms_settings
    install_push_settings
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @agent.update!(phone_number: TO)
    subscribe(@alice)
  end

  teardown do
    remove_push_settings
    remove_voipms_settings
  end

  test "lost reports only ids and error class without leaking error message, numbers, or message text" do
    error = Net::ReadTimeout.new("timed out #{FROM} #{TO} #{BODY}")

    log = capture_log do
      reports = capture_errors do
        TextReceiveJob.lost("1400", error, from: FROM, to: TO)
      end
      matches = reports.select { it[:error].is_a?(RuntimeError) && it[:error].message.include?("Net::ReadTimeout") }
      assert_equal 1, matches.size, "expected 1 RuntimeError report with Net::ReadTimeout, got #{reports.inspect}"
      entry = matches.sole
      assert_equal true, entry[:handled]
      assert_equal({ sms_id: 1400, agent_id: @agent.id }, entry[:context].except(:rails))
      haystack = "#{entry[:error].message}\n#{entry[:context].except(:rails).inspect}"
      [ FROM, TO, BODY, "timed out" ].each do |secret|
        assert_not_includes haystack, secret
      end
    end
    assert_not_includes log, BODY
    assert_not_includes log, FROM

    # Non-numeric sms identifier must not be echoed into log or context
    poisoned_sms = "1400-#{FROM}-#{BODY}"
    poison_log = capture_log do
      poison_reports = capture_errors do
        TextReceiveJob.lost(poisoned_sms, error, from: FROM, to: nil)
      end
      poison_entry = poison_reports.select { it[:error].is_a?(RuntimeError) && it[:error].message.include?("Net::ReadTimeout") }.sole
      assert_equal({}, poison_entry[:context].except(:rails))
      assert_not_includes poison_entry[:error].message + poison_entry[:context].inspect, poisoned_sms
      assert_not_includes poison_entry[:error].message + poison_entry[:context].inspect, FROM
      assert_not_includes poison_entry[:error].message + poison_entry[:context].inspect, BODY
    end
    assert_not_includes poison_log, BODY
    assert_not_includes poison_log, FROM
  end

  test "perform reports once with sms_id only when Voipms.received_text returns nil and does not raise" do
    stub_voipms(status: "no_sms")

    log = capture_log do
      reports = capture_errors do
        assert_nothing_raised { TextReceiveJob.perform_now("555") }
      end
      matches = reports.select { it[:error].is_a?(RuntimeError) }
      assert_equal 1, matches.size, "expected 1 dropped-text RuntimeError report, got #{reports.inspect}"
      entry = matches.sole
      assert_equal true, entry[:handled]
      assert_equal :warning, entry[:severity]
      assert_equal({ sms_id: 555 }, entry[:context].except(:rails, :job))
    end
    assert_match(/555/, log)
  end

  test "perform keeps a provider id as given, a non-numeric one too" do
    install_sidecar_settings
    create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")

    TextReceiveJob.perform_now("telnyx:in-1", from: "4165550199", to: @agent.phone_number, body: "From Telnyx", at: Time.current)
    TextReceiveJob.perform_now("1400", from: "4165550199", to: @agent.phone_number, body: "From voip.ms", at: Time.current)

    assert_equal [ "text:#{@agent.id}:telnyx:in-1", "text:#{@agent.id}:1400" ],
      @agent.conversation.submissions.order(:id).pluck(:request_id)
  ensure
    remove_sidecar_settings
  end

  private
    def capture_log
      io = StringIO.new
      logger = ActiveSupport::Logger.new(io)
      Rails.logger.broadcast_to(logger)
      yield
      io.string
    ensure
      Rails.logger.stop_broadcasting_to(logger) if logger
    end

    def capture_errors
      reported = []
      subscriber = Struct.new(:events) do
        def report(error, handled:, severity:, context:, source: nil)
          events << { error: error, handled: handled, severity: severity, context: context }
        end
      end.new(reported)
      Rails.error.subscribe(subscriber)
      yield
      reported
    ensure
      Rails.error.unsubscribe(subscriber) if subscriber
    end
end
