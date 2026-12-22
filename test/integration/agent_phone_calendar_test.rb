require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# Her calendar on her owner's phone (docs/calendar.md, "On a phone"): with a
# mailbox of her own, its CalDAV address, username and password, the password
# shown once and only to the workspace's owner; or, the simple way, a
# read-only feed at a link of its own, which its owner can reset.
class AgentPhoneCalendarTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include CaldavTestHelper

  PASSWORD = "synthetic-dav-password-1"

  setup do
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @agent = @owner.agents.sole
  end

  test "the owner sees where to add her calendar, and its password once, by asking for it" do
    @agent.update!(caldav_username: "robin.maya@agents.example", caldav_password: PASSWORD, mailbox_created_at: Time.current)

    get agent_channels_path(@agent)
    assert_select "#phone_calendar", /dav\.mxroute\.com\/robin\.maya@agents\.example\//
    assert_select "#phone_calendar", /robin\.maya@agents\.example/
    assert_not_includes response.body, PASSWORD

    post agent_calendar_password_path(@agent)
    assert_response :success
    assert_includes response.body, PASSWORD
    assert_equal "no-store", response.headers["Cache-Control"]

    post agent_calendar_password_path(@agent)
    assert_not_includes response.body, PASSWORD
    get agent_channels_path(@agent)
    assert_not_includes response.body, PASSWORD
  end

  test "another member of a shared workspace is never shown the password" do
    shared = Workspace.create!(name: "Household")
    shared.memberships.create!(user: @owner, role: "owner")
    agent = shared.agents.create!(user: @owner, name: "Shared", instructions: "Help.", model: Agent.models.first,
      caldav_username: "shared@agents.example", caldav_password: PASSWORD, mailbox_created_at: Time.current)
    shared.memberships.create!(user: create_user(name: "Bob"), role: "member")
    reset!
    sign_in_via_ajent(name: "Bob", subject: "sub-bob", email: "bob@example.com")
    get workspace_path(shared)

    get agent_channels_path(agent)
    assert_select "#phone_calendar", count: 0
    post agent_calendar_password_path(agent)
    assert_response :not_found
    patch agent_calendar_feed_path(agent)
    assert_response :not_found
    assert_nil agent.reload.caldav_password_revealed_at
  end

  test "the feed is her own events and reminders due at a time, at her link alone, with no sign-in" do
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    other = create_user(name: "Theo").agents.sole
    caldav_put "calendar", "dentist", ics("VEVENT", "DTSTART:#{stamp(2.days.from_now)}", "DTEND:#{stamp(2.days.from_now + 1.hour)}", "SUMMARY:Dentist")
    caldav_put "tasks", "call", ics("VTODO", "DUE:#{stamp(3.days.from_now)}", "SUMMARY:Call the bank")
    caldav_put "tasks", "someday", ics("VTODO", "SUMMARY:Someday")
    caldav_put "tasks", "done", ics("VTODO", "DUE:#{stamp(1.day.from_now)}", "STATUS:COMPLETED", "SUMMARY:Done already")
    reset!

    get calendar_feed_path(token: @agent.calendar_feed_token)
    assert_response :success
    assert_equal "text/calendar", response.media_type
    assert_equal "max-age=300, private", response.headers["Cache-Control"]
    events = Icalendar::Calendar.parse(response.body).sole.events
    assert_equal [ "Dentist", "Reminder: Call the bank" ], events.map { it.summary.to_s }.sort
    assert_empty Icalendar::Calendar.parse(response.body).sole.todos

    get calendar_feed_path(token: other.calendar_feed_token)
    assert_response :success
    assert_empty Icalendar::Calendar.parse(response.body).sole.events
    assert_not_includes response.body, "Dentist"

    get calendar_feed_path(token: "not-a-token")
    assert_response :not_found
  ensure
    remove_caldav
  end

  test "a reset link ends the old one" do
    old = @agent.calendar_feed_token
    get agent_channels_path(@agent)
    assert_select "#phone_calendar a[href=?]", "webcal://#{URI(DurableAssistants.config(:app, :url)).host}/calendars/#{old}.ics"

    patch agent_calendar_feed_path(@agent)
    assert_redirected_to agent_channels_path(@agent)
    assert_not_equal old, @agent.reload.calendar_feed_token

    reset!
    get calendar_feed_path(token: old)
    assert_response :not_found
    get calendar_feed_path(token: @agent.calendar_feed_token)
    assert_response :success
  end

  test "with her calendar server down, the feed is an empty calendar, not an error" do
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    stub_request(:any, /\A#{Regexp.escape(CaldavTestHelper::URL)}/).to_raise(Errno::ECONNREFUSED)
    reset!

    report = assert_error_reported(RuntimeError) { get calendar_feed_path(token: @agent.calendar_feed_token) }
    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Caldav::Error"
    assert_equal @agent.id, report.context[:agent_id]
    assert_not_includes report.inspect, @agent.calendar_feed_token
    assert_not_includes report.inspect, "app-password"
    assert_response :success
    calendar = Icalendar::Calendar.parse(response.body).sole
    assert_empty calendar.events
  ensure
    remove_caldav
  end

  private
    def stamp(time) = time.utc.strftime("%Y%m%dT%H%M%SZ")

    def ics(component, *lines)
      [ "BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:#{component}", "UID:#{SecureRandom.uuid}", "DTSTAMP:20261201T000000Z", *lines, "END:#{component}", "END:VCALENDAR", "" ].join("\r\n")
    end
end
