require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/fake_google_calendar"
require_relative "support/outbound"
require_relative "support/scripted_run"
require_relative "support/google_by_text"

# Her owner texts her to change their Google Calendar (#1094), and Calendar is
# FakeGoogleCalendar, so a test sees every change Calendar was asked for and
# whether guests were told (EvalGoogleByText).
class GoogleCalendarTextEvalTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, EvalOutbound, EvalScriptedRun, EvalGoogleByText, ActiveJob::TestHelper

  OWNER = "alice@home.example.test"
  SCOPE = "https://www.googleapis.com/auth/calendar.calendarlist.readonly https://www.googleapis.com/auth/calendar.events"
  WEEK = { "time_min" => "2026-12-08T12:00:00-08:00", "time_max" => "2026-12-15T12:00:00-08:00" }.freeze

  setup do
    @calendar = FakeGoogleCalendar.new(owner: OWNER, scopes: @google_scopes)
    stub_request(:any, %r{\A#{FakeGoogleCalendar::BASE}}).to_rack(@calendar)
    @calendar.add("e-dentist", summary: "Dentist", start: "2026-12-10T10:00:00-08:00", finish: "2026-12-10T11:00:00-08:00")
    @calendar.add("e-gym", summary: "Gym", start: "2026-12-10T18:00:00-08:00", finish: "2026-12-10T19:00:00-08:00")
    @calendar.add("e-standup", summary: "Team standup", start: "2026-12-09T09:00:00-08:00", finish: "2026-12-09T09:15:00-08:00",
      attendees: [ OWNER, "kim@team.example.test" ])
  end

  test "her owner texts to move the dentist to 3pm Thursday: it moves, with no card, and nothing else changes" do
    connector = connect_google(:calendar).core_connectors.sole.mcp_server
    assert_equal SCOPE, connector.oauth_scope, "the gallery's Calendar scopes"
    assert_equal "ask", Workspace::ApprovalPolicy.of(@jane.workspace).name, "the strictest policy"
    travel_to(NOON) do
      texts "move my dentist appointment to 3pm Thursday"
      found = called("l1", "mcp__calendar__list_events", WEEK.merge("query" => "dentist"))
      assert_equal %w[ e-dentist ], found.result["events"].pluck("event_id")

      moved = called("u1", "mcp__calendar__update_event",
        "event_id" => "e-dentist", "start" => "2026-12-10T15:00:00-08:00", "end" => "2026-12-10T16:00:00-08:00")
      assert_nil moved.approval, "no card"
      assert_equal "succeeded", moved.state
      run_ends("Done: the dentist is now Thursday 3–4pm.", tool_call: "u1")
    end

    assert_equal [ { patch: "e-dentist", fields: %w[ end start ], send_updates: "none" } ], @calendar.changes
    assert_equal [ "2026-12-10T15:00:00-08:00", "2026-12-10T16:00:00-08:00" ],
      @calendar.events["e-dentist"].values_at("start", "end").map { it["dateTime"] }
    assert_equal "2026-12-10T18:00:00-08:00", @calendar.events["e-gym"].dig("start", "dateTime")
  end

  test "her owner texts to add a lunch with nobody invited: it is added, with no card" do
    connect_google(:calendar)
    travel_to(NOON) do
      texts "put lunch on my calendar Friday at noon"
      added = called("c1", "mcp__calendar__create_event",
        "summary" => "Lunch", "start" => "2026-12-11T12:00:00-08:00", "end" => "2026-12-11T13:00:00-08:00")
      assert_nil added.approval
      assert_equal "succeeded", added.state
    end

    assert_equal [ { insert: "e4", send_updates: "none" } ], @calendar.changes
    assert_equal "Lunch", @calendar.events["e4"]["summary"]
  end

  test "moving the standup while emailing its guest waits for her owner's yes by text, even where everything is approved" do
    connect_google(:calendar)
    @jane.workspace.owner.update!(when_missed: "text")
    @jane.workspace.update!(approval_policy: "everything")
    move = { "event_id" => "e-standup", "start" => "2026-12-09T10:00:00-08:00", "end" => "2026-12-09T10:15:00-08:00", "send_updates" => "all" }
    travel_to(NOON) do
      texts "move standup to 10 and let Kim know"
      moving = called("u1", "mcp__calendar__update_event", move)
      assert moving.awaiting_person?
      assert_empty @calendar.changes
    end
    travel_to(NOON + 1.minute) do
      approves_by_text
      assert_equal "succeeded", called("u1", "mcp__calendar__update_event", move).state
    end

    assert_equal [ { patch: "e-standup", fields: %w[ end start ], send_updates: "all" } ], @calendar.changes
  end

  test "deleting the gym waits for her owner's yes by text, even where everything is approved, then it is gone" do
    connect_google(:calendar)
    @jane.workspace.owner.update!(when_missed: "text")
    @jane.workspace.update!(approval_policy: "everything")
    travel_to(NOON) do
      texts "delete gym from my calendar"
      deleting = called("d1", "mcp__calendar__delete_event", "event_id" => "e-gym")
      assert deleting.awaiting_person?
      assert_empty @calendar.changes
    end
    travel_to(NOON + 1.minute) do
      approves_by_text
      assert_equal "succeeded", called("d1", "mcp__calendar__delete_event", "event_id" => "e-gym").state
    end

    assert_equal [ { delete: "e-gym", send_updates: "none" } ], @calendar.changes
    assert_not @calendar.events.key?("e-gym")
  end
end
