require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# Her calendar on home's card: her next three events and her open reminders,
# read from her own CalDAV account in a frame of its own, so the card never
# waits for it. Without an account, it says she has none set up yet; with the
# server down or another read failure, it reports the error and says her
# calendar didn't load.
class CardHomeCalendarTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, CaldavTestHelper

  NOT_SET_UP = "Her calendar isn’t set up yet."
  DIDNT_LOAD = "Her calendar didn’t load. Refresh to try again."
  CONNECT = "Connect Google Calendar to see her week here."
  REMINDERS_DIDNT_LOAD = "Her reminders didn’t load. Refresh to try again."
  BOUND = 10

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

  test "home renders without calling a CalDAV server that never answers" do
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    never_answers = Queue.new
    called = false
    stub_request(:any, /\A#{Regexp.escape(CaldavTestHelper::URL)}/).to_return do
      called = true
      flunk "CalDAV fake waited #{BOUND}s without an answer" if never_answers.pop(timeout: BOUND).nil?
      { status: 207 }
    end

    get root_path

    assert_response :success
    assert_not called, "home page must not call CalDAV while rendering"
    assert_select "turbo-frame##{dom_id(@agent, :calendar)}[src=?][loading=lazy]", agent_calendar_path(@agent)
  ensure
    never_answers&.close
    remove_caldav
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
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    caldav_put "calendar", "broken", "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nDTSTART;VALUE=DATE:not-a-date\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"

    report = assert_error_reported(RuntimeError) { get agent_calendar_path(@agent) }

    assert report.handled
    assert_equal @agent.id, report.context[:agent_id]
    assert_match(/\AAgent calendar card failed \([A-Z][\w:]+\)\z/, report.error.message)
    assert_no_match "not-a-date", report.error.message
    assert_response :success
    assert_select "turbo-frame##{dom_id(@agent, :calendar)}" do
      assert_select "p", DIDNT_LOAD
      assert_select "h4", "Her reminders"
      assert_select "p", REMINDERS_DIDNT_LOAD
    end
  ensure
    remove_caldav
  end

  test "no CalDAV account: she has no calendar set up yet, and her reminders say she has none" do
    assert_no_error_reported { get agent_calendar_path(@agent) }

    assert_response :success
    assert_select "turbo-frame##{dom_id(@agent, :calendar)}" do
      assert_select "p", NOT_SET_UP
      assert_select "h4", "Her reminders"
      assert_select "p", "No open reminders."
      assert_select "p", text: "Checking her reminders…", count: 0
    end
  end

  test "a self-serve owner without Google Calendar is asked to connect it, never told it is checking or that nothing is coming up" do
    @agent.workspace.update!(self_serve: true)
    get root_path

    assert_select "turbo-frame##{dom_id(@agent, :calendar)}" do
      assert_select "a[href=?]", workspace_connectors_path(@agent.workspace), text: CONNECT
      assert_select "p", text: /Checking her calendar/, count: 0
      assert_select "p", text: /Checking her reminders/
    end

    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    get agent_calendar_path(@agent)
    assert_select "a[href=?]", workspace_connectors_path(@agent.workspace), text: CONNECT
    assert_select ".home-calendar__none", text: "No events coming up.", count: 0
    assert_select ".home-calendar__none", text: "No open reminders."
  ensure
    remove_caldav
  end

  test "the calendar server down reports the error and says her calendar didn't load" do
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    stub_request(:any, /\A#{Regexp.escape(CaldavTestHelper::URL)}/).to_raise(Errno::ECONNREFUSED)

    report = assert_error_reported(RuntimeError) do
      get agent_calendar_path(@agent)
    end
    assert report.handled?
    assert_equal @agent.id, report.context[:agent_id]
    assert_equal "Agent calendar card failed (DurableAssistants::Caldav::Error)", report.error.message

    assert_response :success
    assert_select "turbo-frame##{dom_id(@agent, :calendar)}" do
      assert_select "p", DIDNT_LOAD
      assert_select "h4", "Her reminders"
      assert_select "p", REMINDERS_DIDNT_LOAD
      assert_select "p", text: NOT_SET_UP, count: 0
    end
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
      report = assert_error_reported(RuntimeError) { get agent_calendar_path(@agent) }
      assert report.handled?
      assert_equal @agent.id, report.context[:agent_id]
      assert_equal "Agent calendar card failed (DurableAssistants::Caldav::Error)", report.error.message
      assert_select "turbo-frame##{dom_id(@agent, :calendar)} p", DIDNT_LOAD
    end
  ensure
    Rails.cache = cache
    remove_caldav
  end

  test "a Late timeout is cached for the window, reported once, and reads again past the window" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    calls = 0
    stub_request(:any, /\A#{Regexp.escape(CaldavTestHelper::URL)}/).to_return do
      calls += 1
      raise Agent::Agenda::Late, "execution expired"
    end

    travel_to Time.utc(2026, 12, 7, 15) do
      report = assert_error_reported(RuntimeError) { get agent_calendar_path(@agent) }
      assert report.handled?
      assert_equal @agent.id, report.context[:agent_id]
      assert_equal "Agent calendar card failed (Agent::Agenda::Late)", report.error.message
      assert_equal 1, calls
      assert_response :success
      assert_select "turbo-frame##{dom_id(@agent, :calendar)}" do
        assert_select "p", DIDNT_LOAD
        assert_select "p", REMINDERS_DIDNT_LOAD
      end

      assert_no_error_reported { get agent_calendar_path(@agent) }
      assert_equal 1, calls, "second load within the cache window must not call CalDAV"
      assert_response :success
      assert_select "turbo-frame##{dom_id(@agent, :calendar)} p", DIDNT_LOAD
      assert_no_match "app-password", Marshal.dump(Rails.cache.instance_variable_get(:@data).values)

      travel Agent::Agenda::KEPT + 1.second
      remove_caldav
      install_caldav(username: "agent-1", password: "app-password")
      event "a", "Dentist", "20261208T150000Z"
      assert_no_error_reported { get agent_calendar_path(@agent) }
      assert_response :success
      assert_equal [ "Dentist" ], css_select(".home-calendar__events li strong").map(&:text)
    end
  ensure
    Rails.cache = cache
    remove_caldav
  end

  test "her calendar card asks CalDAV for incomplete tasks only" do
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    task "open", "Renew the parking permit"
    caldav_put "tasks", "done", "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VTODO\r\nUID:done\r\nSTATUS:COMPLETED\r\nCOMPLETED:20261206T150000Z\r\nSUMMARY:Pay the gas bill\r\nEND:VTODO\r\nEND:VCALENDAR\r\n"

    returned = []
    recording = ->(req, res) do
      next unless req.method == :report && req.uri.path.end_with?("/tasks/")
      returned.concat Nokogiri::XML(res.body).remove_namespaces!.xpath("//response/href").map { File.basename(it.text, ".ics") }
    end
    WebMock.after_request(&recording)
    get agent_calendar_path(@agent)

    assert_response :success
    assert_equal [ "Renew the parking permit" ], css_select(".home-calendar__reminders li strong").map(&:text)
    assert_equal %w[ open ], returned
    assert_requested(:report, "#{CaldavTestHelper::URL}/agent-1/tasks/", times: 1) do |req|
      xml = Nokogiri::XML(req.body).remove_namespaces!
      xml.at_xpath("//comp-filter[@name='VTODO']/prop-filter[@name='COMPLETED']/is-not-defined").present? &&
        xml.at_xpath("//comp-filter[@name='VTODO']/time-range").nil? &&
        xml.at_xpath("//comp-filter[@name='VTODO']/prop-filter[@name='STATUS']").nil?
    end
  ensure
    WebMock::CallbackRegistry.callbacks.reject! { it[:block] == recording }
    remove_caldav
  end

  test "slow reminder lists show what loaded plus one missed-lists note, reported once per window" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    share_caldav_list("slow-one", title: "Slow one", component: "VTODO")
    share_caldav_list("slow-two", title: "Slow two", component: "VTODO")
    event "a", "Dentist", "20261208T150000Z"
    task "open", "Renew the parking permit"
    slow_hits = 0
    stub_request(:report, %r{\A#{Regexp.escape(CaldavTestHelper::URL)}/agent-1/slow-(?:one|two)/\z}).to_return do
      slow_hits += 1
      raise Net::ReadTimeout
    end

    reports = []
    subscriber = Data.define(:reports) { def report(error, **) = reports << error }.new(reports)
    Rails.error.subscribe(subscriber)

    travel_to Time.utc(2026, 12, 7, 15) do
      report = assert_error_reported(RuntimeError) { get agent_calendar_path(@agent) }
      assert report.handled?
      assert_equal @agent.id, report.context[:agent_id]
      assert_equal "Agent calendar card failed (Agent::Agenda::Late)", report.error.message
      assert_equal 1, reports.size, "multiple slow lists must report once, not per list"
      assert_response :success
      assert_equal [ "Dentist" ], css_select(".home-calendar__events li strong").map(&:text)
      assert_equal [ "Renew the parking permit" ], css_select(".home-calendar__reminders li strong").map(&:text)
      assert_select ".home-calendar__none", text: "Couldn’t reach 2 lists; it tries again in a few minutes."
      assert_select "p", text: DIDNT_LOAD, count: 0

      assert_no_error_reported { get agent_calendar_path(@agent) }
      assert_equal 2, slow_hits, "second load within the cache window must not call CalDAV"
      assert_select ".home-calendar__events li strong", "Dentist"
      assert_select ".home-calendar__none", text: "Couldn’t reach 2 lists; it tries again in a few minutes."
      assert_no_match "app-password", Marshal.dump(Rails.cache.instance_variable_get(:@data).values)

      travel Agent::Agenda::KEPT + 1.second
      remove_caldav
      install_caldav(username: "agent-1", password: "app-password")
      event "a", "Dentist", "20261208T150000Z"
      task "open", "Renew the parking permit"
      assert_no_error_reported { get agent_calendar_path(@agent) }
      assert_equal [ "Dentist" ], css_select(".home-calendar__events li strong").map(&:text)
      assert_select ".home-calendar__none", text: /Couldn’t reach/, count: 0
    end
  ensure
    Rails.error.unsubscribe(subscriber) if subscriber
    Rails.cache = cache
    remove_caldav
  end

  test "one slow reminder list uses singular list wording and keeps what loaded" do
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    share_caldav_list("slow-one", title: "Slow one", component: "VTODO")
    event "a", "Dentist", "20261208T150000Z"
    task "open", "Renew the parking permit"
    stub_request(:report, "#{CaldavTestHelper::URL}/agent-1/slow-one/").to_raise(Net::ReadTimeout)

    travel_to Time.utc(2026, 12, 7, 15) do
      report = assert_error_reported(RuntimeError) { get agent_calendar_path(@agent) }
      assert_equal "Agent calendar card failed (Agent::Agenda::Late)", report.error.message
      assert_response :success
      assert_equal [ "Dentist" ], css_select(".home-calendar__events li strong").map(&:text)
      assert_equal [ "Renew the parking permit" ], css_select(".home-calendar__reminders li strong").map(&:text)
      assert_select ".home-calendar__none", text: "Couldn’t reach 1 list; it tries again in a few minutes."

      remove_caldav
      install_caldav(username: "agent-1", password: "app-password")
      event "a", "Dentist", "20261208T150000Z"
      assert_no_error_reported { get agent_calendar_path(@agent) }
      assert_select ".home-calendar__none", text: /Couldn’t reach/, count: 0
    end
  ensure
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
