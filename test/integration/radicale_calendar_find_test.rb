require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# calendar_find against recorded stock Radicale 3.8.0.0 responses
# (test/fixtures/files/radicale/calendar_find/, docs/calendar.md). Radicale
# before 3.9.0 checks a non-repeating event with a TZID against an expanded
# range by its wall-clock time read as UTC, so a short window in a zone behind
# UTC comes back empty unless calendar_find widens the server query by SLACK
# and filters overlaps? itself.
class RadicaleCalendarFindTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActiveJob::TestHelper

  URL = "https://radicale.example.test"
  FIXTURES = Rails.root.join("test/fixtures/files/radicale/calendar_find")

  RECORDED_RANGES = {
    [ "20261123T180000Z", "20261123T190000Z" ] => "report_hour_narrow.xml",
    [ "20261123T040000Z", "20261124T090000Z" ] => "report_hour_widened.xml",
    [ "20261123T080000Z", "20261124T080000Z" ] => "report_day_narrow.xml",
    [ "20261122T180000Z", "20261124T220000Z" ] => "report_day_widened.xml"
  }.freeze

  setup do
    @previous_url = Rails.application.config.x.caldav[:url]
    Rails.application.config.x.caldav[:url] = URL
    @agent = create_user(name: "Avery").agents.sole
    @agent.update!(caldav_username: "agent-avery", caldav_password: "any-password", time_zone: "Pacific Time (US & Canada)")
    @conversation = create_conversation(@agent)
    @ranges = []

    stub_request(:report, "#{URL}/agent-avery/calendar-avery/").to_return do |request|
      xml = Nokogiri::XML(request.body)
      range = xml.at_xpath("//c:time-range", "c" => "urn:ietf:params:xml:ns:caldav")
      pair = [ range["start"], range["end"] ]
      @ranges << pair
      # Stock Radicale 3.8.0.0 returned empty for the un-widened Pacific hour.
      fixture = RECORDED_RANGES.fetch(pair, "report_hour_narrow.xml")
      { status: 207, headers: { "Content-Type" => "application/xml; charset=utf-8" }, body: FIXTURES.join(fixture).read }
    end
  end

  teardown do
    Rails.application.config.x.caldav[:url] = @previous_url
  end

  test "an event inside a one-hour window on a named list comes back, saved here or by a phone" do
    assert_equal [ "Coffee with Avery", "Call with Avery" ], titles("2026-11-23T10:00", "2026-11-23T11:00")
    assert_equal [ "Early run", "Standup", "Coffee with Avery", "Call with Avery", "Walk with Avery" ], titles("2026-11-23", "2026-11-24")
    assert_equal [
      [ "20261123T040000Z", "20261124T090000Z" ],
      [ "20261122T180000Z", "20261124T220000Z" ]
    ], @ranges
  end

  private
    def titles(from, to)
      found = run_call("f-#{from}", "calendar_find", "kind" => "events", "list" => "calendar-avery", "from" => from, "to" => to)
      found.dig(:result, :events).pluck(:title)
    end

    def run_call(call_id, tool, arguments)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      receive = -> { Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest]).deep_symbolize_keys }
      receive.call
      perform_enqueued_jobs(only: InvocationCallJob)
      receive.call
    end
end
