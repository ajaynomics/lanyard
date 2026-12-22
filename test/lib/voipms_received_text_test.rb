require "test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A received text, read back from voip.ms by its id: what voip.ms itself lists
# for that id, from the install's own account, and nothing else.
class VoipmsReceivedTextTest < ActiveSupport::TestCase
  include VoipmsTestHelper

  Voipms = DurableAssistants::Voipms

  setup { install_voipms_settings }
  teardown { remove_voipms_settings }

  test "reads the text voip.ms lists under that id, as received, asked by id of the install's account" do
    forms = stub_voipms do
      { status: "success", sms: [
        { id: "555", date: "2026-12-05 09:00:00", type: "1", did: "4165550123", contact: "6045550199", message: "YES 1234" }
      ] }
    end

    received = Voipms.received_text(555)

    assert_equal [ "6045550199", "4165550123", "YES 1234" ], [ received.from, received.to, received.body ]
    assert_equal Time.utc(2026, 12, 5, 9), received.at
    form = forms.sole
    assert_equal [ "getSMS", "555", "1", "0" ], form.values_at("method", "sms", "type", "timezone")
    assert_equal "texts@example.com", form["api_username"]
  end

  test "a list without that id, a sent text under it, none at all, or an unreadable date reads as nothing" do
    [
      { status: "success", sms: [ { id: "556", date: "2026-12-05 09:00:00", type: "1", did: "4165550123", contact: "6045550199", message: "YES 1234" } ] },
      { status: "success", sms: [ { id: "555", date: "2026-12-05 09:00:00", type: "0", did: "4165550123", contact: "6045550199", message: "YES 1234" } ] },
      { status: "success", sms: [ { id: "555", date: "soon", type: "1", did: "4165550123", contact: "6045550199", message: "YES 1234" } ] },
      { status: "no_sms" }
    ].each do |answer|
      stub_voipms(answer)
      assert_nil Voipms.received_text(555), answer.to_json
    end
  end

  test "a list voip.ms won't give is an error, which says nothing either way" do
    stub_voipms(status: "invalid_credentials")
    assert_raises(Voipms::Error) { Voipms.received_text(555) }
  end

  test "an unreadable date reports ArgumentError without quoting the value" do
    stub_voipms(status: "success", sms: [
      { id: "555", date: "soon-secret-99", type: "1", did: "4165550123", contact: "6045550199", message: "YES 1234" }
    ])

    report = assert_error_reported(ArgumentError) do
      assert_nil Voipms.received_text(555)
    end

    assert report.handled
    assert_not_includes report.inspect, "soon-secret-99"
  end

  test "an unexpected error parsing a date propagates instead of returning nil" do
    stub_voipms(status: "success", sms: [
      { id: "555", date: "trigger-bug", type: "1", did: "4165550123", contact: "6045550199", message: "YES 1234" }
    ])
    klass = ActiveSupport::TimeZone
    klass.alias_method :original_strptime_for_voipms_test, :strptime
    klass.define_method(:strptime) do |str, fmt, now = self.now|
      raise NoMethodError, "unexpected zone bug" if str == "trigger-bug"
      original_strptime_for_voipms_test(str, fmt, now)
    end

    assert_raises(NoMethodError) { Voipms.received_text(555) }
  ensure
    if klass.method_defined?(:original_strptime_for_voipms_test)
      klass.alias_method :strptime, :original_strptime_for_voipms_test
      klass.remove_method :original_strptime_for_voipms_test
    end
  end

  test "non-parse errors in sent_at propagate loudly instead of returning nil" do
    broken = Object.new
    def broken.to_s = raise("clock broken")

    error = assert_raises(RuntimeError) { Voipms.send(:sent_at, broken) }
    assert_equal "clock broken", error.message
  end
end
