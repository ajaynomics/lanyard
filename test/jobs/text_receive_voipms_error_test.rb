require "test_helper"
require_relative "../test_helpers/voipms_test_helper"

class TextReceiveVoipmsErrorTest < ActiveSupport::TestCase
  include VoipmsTestHelper

  FROM = "+12125550100"
  TO = "+14165550123"
  SECRET = "Confidential 884422"

  setup { install_voipms_settings }
  teardown { remove_voipms_settings }

  test "perform final Voipms::Error rescue reports class-only with sms_id and leaks no message, numbers, or raw sms" do
    stub_voipms { raise DurableAssistants::Voipms::Error, "voip.ms failed #{FROM} #{TO} #{SECRET}" }

    reports = capture_errors { assert_nothing_raised { TextReceiveJob.perform_now("555") } }
    matches = reports.select { it[:error].is_a?(RuntimeError) && it[:error].message.include?("DurableAssistants::Voipms::Error") }
    assert_equal 1, matches.size, "expected 1 RuntimeError report with DurableAssistants::Voipms::Error, got #{reports.inspect}"
    entry = matches.sole
    assert_equal true, entry[:handled]
    assert_equal({ sms_id: 555 }, entry[:context].except(:rails, :job))
    haystack = "#{entry[:error].message}\n#{entry[:context].except(:rails, :job).inspect}"
    [ FROM, TO, SECRET, "voip.ms failed" ].each do |leaked|
      assert_not_includes haystack, leaked
    end

    poisoned_sms = "555-#{FROM}-#{SECRET}"
    poison_reports = capture_errors { assert_nothing_raised { TextReceiveJob.perform_now(poisoned_sms) } }
    poison_entry = poison_reports.select { it[:error].is_a?(RuntimeError) && it[:error].message.include?("DurableAssistants::Voipms::Error") }.sole
    assert_equal({}, poison_entry[:context].except(:rails, :job))
    poison_haystack = "#{poison_entry[:error].message}\n#{poison_entry[:context].except(:rails, :job).inspect}"
    [ poisoned_sms, FROM, TO, SECRET ].each do |leaked|
      assert_not_includes poison_haystack, leaked
    end
  end

  private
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
