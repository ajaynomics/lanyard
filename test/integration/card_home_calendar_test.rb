require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# Her calendar on home's card: her next three events and her open reminders,
# read from her own CalDAV account in a frame of its own, so the card never
# waits for it. Without an account, or with the server down, it says she has
# none set up yet, and the section stays.
class CardHomeCalendarTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, CaldavTestHelper

  NOT_SET_UP = "Her calendar isn’t set up yet."
  DIDNT_LOAD = "Her calendar didn’t load. Refresh to try again."
  REMINDERS_DIDNT_LOAD = "Her reminders didn’t load. Refresh to try again."

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @agent.update!(time_zone: "Eastern Time (US & Canada)")
  end
  teardown { remove_sidecar_settings }

  test "home's card has Her calendar, loaded lazily in its own frame" do
    get root_path

    assert_select "##{dom_id(@agent, :home)}" do
      assert_select "h3", "Her calendar"
      assert_select "turbo-frame##{dom_id(@agent, :calendar)}[src=?][loading=lazy]", agent_calendar_path(@agent)
    end
  end

  test "her next three events, soonest first, and her open reminders" do
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    travel_to Time.utc(2026, 12, 7, 15) do
      event "past", "Breakfast", "20261207T130000Z"
      event "d", "Board meeting", "20261210T150000Z"
      event "a", "Dentist", "20261208T150000Z"
      event "c", "Haircut", "20261209T150000Z"
      event "b", "Lunch with Robin", "20261208T170000Z"
      task "open", "Renew the parking permit", due: "20261211T170000Z"
      task "done", "Pay the gas bill", status: "COMPLETED"

      get agent_calendar_path(@agent), headers: { "Turbo-Frame" => dom_id(@agent, :calendar) }
    end

    assert_response :success
    assert_select "turbo-frame##{dom_id(@agent, :calendar)}" do
      assert_equal [ "Dentist", "Lunch with Robin", "Haircut" ], css_select(".home-calendar__events li strong").map(&:text)
      assert_select ".home-calendar__events li", text: /Dentist.*Tue, Dec 8, 10:00 AM/m
      assert_equal [ "Renew the parking permit" ], css_select(".home-calendar__reminders li strong").map(&:text)
      assert_select "p", text: NOT_SET_UP, count: 0
    end
  ensure
    remove_caldav
  end

  test "each half says when it is empty: no events coming up, no open reminders" do
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    travel_to Time.utc(2026, 12, 7, 15) do
      event "past", "Breakfast", "20261207T130000Z"
      task "done", "Pay the gas bill", status: "COMPLETED"
      get agent_calendar_path(@agent)
      assert_select ".home-calendar__none", text: "No events coming up."
      assert_select ".home-calendar__none", text: "No open reminders."

      task "open", "Renew the parking permit"
      get agent_calendar_path(@agent)
      assert_select ".home-calendar__none", text: "No events coming up."
      assert_select ".home-calendar__reminders li", text: "Renew the parking permit"

      event "a", "Dentist", "20261208T150000Z"
      task "cancelled", "Call the plumber", status: "CANCELLED"
      @caldav_items["tasks"].delete("open")
      get agent_calendar_path(@agent)
      assert_select ".home-calendar__events li strong", text: "Dentist"
      assert_select ".home-calendar__none", text: "No open reminders."
      assert_select ".home-calendar__none", text: "No events coming up.", count: 0
    end
  ensure
    remove_caldav
  end

  test "until her calendar loads, its frame says it is checking her calendar and her reminders" do
    get root_path

    assert_select "turbo-frame##{dom_id(@agent, :calendar)}" do
      assert_select "p", "Checking her calendar…"
      assert_select "h4", "Her reminders"
      assert_select "p", "Checking her reminders…"
    end
  end

  test "a self-serve owner's card frame loads from its own URL into the same frame, with Google connected or not" do
    @agent.workspace.update!(self_serve: true)
    load_frame = lambda do
      get root_path
      frame = css_select("turbo-frame[src][loading=lazy]").find { it["id"] == dom_id(@agent, :calendar) }
      assert frame, "the card has her calendar frame"
      get frame["src"], headers: { "Turbo-Frame" => frame["id"] }
      assert_response :success
      assert_select "turbo-frame##{frame["id"]}" do
        assert_select "h4", "Her reminders"
        assert_select "p", text: /Checking/, count: 0
      end
    end

    load_frame.call
    @agent.workspace.mcp_servers.create!(McpServer.gallery_attributes(:calendar).merge(name: "calendar", user: @agent.user))
    load_frame.call
  end

  test "a read that fails says her calendar didn't load, never Turbo's content missing" do
    read = Agent::Agenda.method(:read)
    Agent::Agenda.define_singleton_method(:read) { |_agent| raise Net::ReadTimeout }

    get agent_calendar_path(@agent)

    assert_response :success
    assert_select "turbo-frame##{dom_id(@agent, :calendar)}" do
      assert_select "p", DIDNT_LOAD
      assert_select "h4", "Her reminders"
      assert_select "p", REMINDERS_DIDNT_LOAD
    end
  ensure
    Agent::Agenda.define_singleton_method(:read, read)
  end

  test "no CalDAV account: she has no calendar set up yet, and her reminders say she has none" do
    get agent_calendar_path(@agent)

    assert_response :success
    assert_select "turbo-frame##{dom_id(@agent, :calendar)}" do
      assert_select "p", NOT_SET_UP
      assert_select "h4", "Her reminders"
      assert_select "p", "No open reminders."
      assert_select "p", text: "Checking her reminders…", count: 0
    end
  end

  test "the calendar server down says the same, not an error" do
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    stub_request(:any, /\A#{Regexp.escape(CaldavTestHelper::URL)}/).to_raise(Errno::ECONNREFUSED)

    get agent_calendar_path(@agent)

    assert_response :success
    assert_select "turbo-frame##{dom_id(@agent, :calendar)} p", NOT_SET_UP
  ensure
    remove_caldav
  end

  test "her calendar is kept briefly, without her login, so the card reads the server once a few minutes" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    travel_to Time.utc(2026, 12, 7, 15) do
      event "a", "Dentist", "20261208T150000Z"
      get agent_calendar_path(@agent)
      stub_request(:any, /\A#{Regexp.escape(CaldavTestHelper::URL)}/).to_raise(Errno::ECONNREFUSED)

      get agent_calendar_path(@agent)
      assert_equal [ "Dentist" ], css_select(".home-calendar__events li strong").map(&:text)
      assert_no_match "app-password", Marshal.dump(Rails.cache.instance_variable_get(:@data).values)

      travel 6.minutes
      get agent_calendar_path(@agent)
      assert_select "turbo-frame##{dom_id(@agent, :calendar)} p", NOT_SET_UP
    end
  ensure
    Rails.cache = cache
    remove_caldav
  end

  test "another person's assistant's calendar is not found" do
    theirs = create_user(name: "Mallory").agents.sole

    get agent_calendar_path(theirs)

    assert_response :not_found
  end

  private
    def event(id, title, start)
      caldav_put "calendar", id, <<~ICS.gsub("\n", "\r\n")
        BEGIN:VCALENDAR
        VERSION:2.0
        PRODID:-//Example//EN
        BEGIN:VEVENT
        UID:#{id}
        DTSTAMP:20261201T120000Z
        DTSTART:#{start}
        SUMMARY:#{title}
        END:VEVENT
        END:VCALENDAR
      ICS
    end

    def task(id, title, due: nil, status: "NEEDS-ACTION")
      caldav_put "tasks", id, <<~ICS.gsub(/^\n/, "").gsub("\n", "\r\n")
        BEGIN:VCALENDAR
        VERSION:2.0
        PRODID:-//Example//EN
        BEGIN:VTODO
        UID:#{id}
        DTSTAMP:20261201T120000Z
        #{"DUE:#{due}" if due}
        STATUS:#{status}
        SUMMARY:#{title}
        END:VTODO
        END:VCALENDAR
      ICS
    end
end
