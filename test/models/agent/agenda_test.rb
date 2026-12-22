require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/caldav_test_helper"

# Agent::Agenda.read bounds slow CalDAV reads with DEADLINE -> Late and lets
# refused CalDAV responses raise for Agents::CalendarsController to report.
class Agent::AgendaTest < ActiveSupport::TestCase
  include AgentTestHelper, CaldavTestHelper

  setup do
    @user = create_user(name: "Alice")
    @agent = @user.agents.sole
    install_caldav(username: "agent-#{@agent.id}", password: "synthetic-dav-password-1")
    @agent.update!(caldav_username: "agent-#{@agent.id}", caldav_password: "synthetic-dav-password-1")
  end

  teardown do
    remove_caldav
  end

  test "read raises Late past its deadline" do
    stub_request(:any, /\A#{Regexp.escape(CaldavTestHelper::URL)}/).to_return { sleep 0.25; { status: 207 } }

    assert_raises(Agent::Agenda::Late) { Agent::Agenda.read(@agent, deadline: 0.05.seconds) }
  end

  test "silent CalDAV server raises Late within the bound with no retry and Net::HTTP timeouts map to Late" do
    server = TCPServer.new("127.0.0.1", 0)
    accepted = []
    acceptor = Thread.new do
      loop { accepted << server.accept }
    rescue IOError, Errno::EBADF
    end
    previous_url = Rails.application.config.x.caldav[:url]
    server_url = "http://127.0.0.1:#{server.addr[1]}"
    Rails.application.config.x.caldav[:url] = server_url

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(Agent::Agenda::Late) { Agent::Agenda.read(@agent, deadline: 0.2.seconds) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2.0
    assert_equal 1, accepted.size

    [ Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout ].each do |error_class|
      stub_request(:any, /\A#{Regexp.escape(server_url)}/).to_raise(error_class)
      assert_raises(Agent::Agenda::Late, error_class.name) { Agent::Agenda.read(@agent) }
    end
  ensure
    Rails.application.config.x.caldav[:url] = previous_url
    server&.close
    acceptor&.join(2)
    accepted&.each { it.close unless it.closed? }
  end

  test "second CalDAV call raises Late without a socket wait once the first eats the budget" do
    now = 100.0
    base = @agent.own_caldav
    base.define_singleton_method(:monotonic_now) { now }
    bounded = base.within(1.0)

    assert_not_empty bounded.lists
    now = 101.1
    assert_raises(DurableAssistants::Caldav::Late) { bounded.items("calendar", "events") }
    assert_not_requested(:report, /\A#{Regexp.escape(CaldavTestHelper::URL)}/)
  end

  test "read lets a refused CalDAV error raise to the calendar card caller" do
    stub_request(:any, /\A#{Regexp.escape(CaldavTestHelper::URL)}/).to_return(status: 403, body: "Forbidden")

    assert_raises(DurableAssistants::Caldav::Error) { Agent::Agenda.read(@agent) }
  end

  test "read returns a partial agenda when one list is late and raises Late when every list is late" do
    share_caldav_list("slow-tasks", title: "Slow tasks", component: "VTODO")
    caldav_put "calendar", "e1", "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:e1\r\nDTSTART:20261208T150000Z\r\nSUMMARY:Dentist\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
    stub_request(:report, "#{CaldavTestHelper::URL}/agent-#{@agent.id}/slow-tasks/").to_raise(Net::ReadTimeout)

    travel_to Time.utc(2026, 12, 7, 15) do
      agenda = nil
      report = assert_error_reported(RuntimeError) { agenda = Agent::Agenda.read(@agent) }
      assert_equal "Agent calendar card failed (Agent::Agenda::Late)", report.error.message
      assert_equal [ "Dentist" ], agenda.events.map(&:title)
      assert_equal 1, agenda.missed_lists

      stub_request(:report, "#{CaldavTestHelper::URL}/agent-#{@agent.id}/slow-tasks/").to_return(status: 403, body: "Forbidden")
      assert_raises(DurableAssistants::Caldav::Error) { Agent::Agenda.read(@agent) }

      stub_request(:report, %r{\A#{Regexp.escape(CaldavTestHelper::URL)}/agent-#{@agent.id}/}).to_raise(Net::ReadTimeout)
      assert_error_reported(RuntimeError) do
        assert_raises(Agent::Agenda::Late) { Agent::Agenda.read(@agent) }
      end
    end
  end

  # GlitchTip #2420: on a cold read the lists were read one after another, so
  # one slow list used up the deadline of every list after it, and the card
  # said nothing loaded. Each list now has the whole deadline to itself.
  test "a slow list costs only itself: the others load, and the report says how long and which list" do
    share_caldav_list("work", title: "Maya's work", component: "VEVENT")
    caldav_put "work", "e1", "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:e1\r\nDTSTART:20261208T150000Z\r\nSUMMARY:Standup\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
    caldav_put "tasks", "t1", "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VTODO\r\nUID:t1\r\nSUMMARY:Pay rent\r\nEND:VTODO\r\nEND:VCALENDAR\r\n"
    stub_request(:report, "#{CaldavTestHelper::URL}/agent-#{@agent.id}/calendar/")
      .to_return { sleep 0.4; { status: 207, body: '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:"></d:multistatus>' } }

    travel_to Time.utc(2026, 12, 7, 15) do
      agenda = nil
      report = assert_error_reported(RuntimeError) { agenda = Agent::Agenda.read(@agent, deadline: 0.2.seconds) }
      assert_equal [ [ "Standup" ], [ "Pay rent" ], 1 ], [ agenda.events.map(&:title), agenda.reminders.map(&:title), agenda.missed_lists ]

      context = report.context
      assert_equal [ @agent.id, 1, [ Digest::SHA256.hexdigest("calendar").first(10) ] ], context.values_at(:agent_id, :missed, :lists)
      assert_includes 200..2_000, context[:elapsed_ms]
      assert_no_match(/calendar|work|tasks|Maya|Standup/, context.to_json, "the report names no list, title or item")
    end
  end

  test "a list of events and tasks both that misses counts as one list missed" do
    stub_request(:report, "#{CaldavTestHelper::URL}/agent-#{@agent.id}/calendar/").to_raise(Net::ReadTimeout)
    both = [ { list: "calendar", kinds: [ "events", "tasks" ] }, { list: "tasks", kinds: [ "tasks" ] } ]

    agenda = Agent::Agenda.new(@agent.own_caldav.within(1), Time.zone, lists: both)
    assert_equal [ 1, [ "calendar" ] ], [ agenda.missed_lists, agenda.missed ]
  end

  test "read reuses the cached PROPFIND lists within KEPT when the agenda cache misses" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    travel_to Time.utc(2026, 12, 7, 15) do
      Agent::Agenda.read(@agent)
      Rails.cache.delete([ @agent, :agenda, 2 ])
      Agent::Agenda.read(@agent)
      assert_requested(:propfind, "#{CaldavTestHelper::URL}/agent-#{@agent.id}/", times: 1)

      travel Agent::Agenda::KEPT + 1.second
      Agent::Agenda.read(@agent)
      assert_requested(:propfind, "#{CaldavTestHelper::URL}/agent-#{@agent.id}/", times: 2)
    end
  ensure
    Rails.cache = cache
  end

  test "a Late read is cached per agent for KEPT, reported once per window, and retried after the window" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    other = create_user(name: "Bob").agents.sole
    other_dav = "agent-#{other.id}"
    other.update!(caldav_username: other_dav, caldav_password: "synthetic-dav-password-2")
    calls = Hash.new(0)
    stub_request(:any, /\A#{Regexp.escape(CaldavTestHelper::URL)}/).to_return do |req|
      user = Base64.decode64(req.headers.fetch("Authorization").delete_prefix("Basic ")).split(":").first
      calls[user] += 1
      raise Agent::Agenda::Late, "execution expired" if user == "agent-#{@agent.id}"
      { status: 207, body: '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:"></d:multistatus>' }
    end

    travel_to Time.utc(2026, 12, 7, 15) do
      report = assert_error_reported(RuntimeError) do
        assert_raises(Agent::Agenda::Late) { Agent::Agenda.read(@agent) }
      end
      assert report.handled?
      assert_equal @agent.id, report.context[:agent_id]
      assert_equal "Agent calendar card failed (Agent::Agenda::Late)", report.error.message
      assert_equal 1, calls["agent-#{@agent.id}"]

      assert_no_error_reported do
        assert_raises(Agent::Agenda::Late) { Agent::Agenda.read(@agent) }
      end
      assert_equal 1, calls["agent-#{@agent.id}"], "second read within KEPT must not call CalDAV"

      assert_instance_of Agent::Agenda, Agent::Agenda.read(other)
      assert_operator calls[other_dav], :>=, 1

      travel Agent::Agenda::KEPT + 1.second
      assert_error_reported(RuntimeError) do
        assert_raises(Agent::Agenda::Late) { Agent::Agenda.read(@agent) }
      end
      assert_equal 2, calls["agent-#{@agent.id}"], "read past KEPT must call CalDAV again"
    end
  ensure
    Rails.cache = cache
  end
end
