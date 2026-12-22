require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Agent::Alarm.in_list against recorded stock Radicale 3.8.0.0 responses
# (test/fixtures/files/radicale/alarm/, docs/calendar.md). Confirms the VTODO
# REPORT asks for open tasks only (no COMPLETED property, RFC 4791 7.8.9), so
# Radicale excludes completed tasks before Rails parses them while keeping open
# tasks without STATUS and undated tasks with an absolute alarm.
class RadicaleAlarmTest < ActiveSupport::TestCase
  include AgentTestHelper

  URL = "https://radicale.example.test"
  FIXTURES = Rails.root.join("test/fixtures/files/radicale/alarm")
  ALARM = Time.utc(2026, 11, 19, 19, 15)

  setup do
    @previous_url = Rails.application.config.x.caldav[:url]
    Rails.application.config.x.caldav[:url] = URL
    @agent = create_user(name: "Avery").agents.sole
    @agent.update!(caldav_username: "agent-avery", caldav_password: "any-password", time_zone: "Eastern Time (US & Canada)")
    @returned = []

    stub_request(:propfind, "#{URL}/agent-avery/").to_return(
      status: 207, headers: { "Content-Type" => "application/xml; charset=utf-8" },
      body: FIXTURES.join("propfind_home.xml").read
    )
    stub_request(:report, "#{URL}/agent-avery/tasks/").to_return do |request|
      xml = Nokogiri::XML(request.body).remove_namespaces!
      filtered = xml.at_xpath("//comp-filter[@name='VTODO']/prop-filter[@name='COMPLETED']/is-not-defined").present? &&
        xml.at_xpath("//comp-filter[@name='VTODO']/time-range").nil? &&
        xml.at_xpath("//comp-filter[@name='VTODO']/prop-filter[@name='STATUS']").nil?
      fixture = filtered ? "report_incomplete.xml" : "report_unfiltered.xml"
      body = FIXTURES.join(fixture).read
      @returned.concat Nokogiri::XML(body).remove_namespaces!.xpath("//response/href").map { File.basename(it.text, ".ics") }
      { status: 207, headers: { "Content-Type" => "application/xml; charset=utf-8" }, body: body }
    end
  end

  teardown do
    Rails.application.config.x.caldav[:url] = @previous_url
  end

  test "alarm read asks Radicale for open tasks only, keeping statusless and undated alarms" do
    caldav = @agent.alarm_caldav
    list = Agent::Alarm.own_lists(caldav).sole
    alarms = Agent::Alarm.in_list(@agent, caldav, list, from: ALARM - 1.minute, to: ALARM + 30.seconds)

    assert_equal [ "No due date", "No status" ], alarms.map(&:title).sort
    assert_equal %w[ statusless undated ], @returned.sort, "Radicale must exclude COMPLETED tasks before Rails parses them"
  end
end
