require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/caldav_test_helper"
require_relative "../../test_helpers/passbolt_test_helper"

# A routine is a repeating event on the agent's own calendar, and a one-off
# a task due once on her own task list, each with a reminder at its time:
# the alarm the clock already reads (Agent::Alarm) is what wakes her.
# Nothing is kept in Rails.
class Tool::AddRoutineTest < ActiveSupport::TestCase
  include AgentTestHelper
  include CaldavTestHelper
  include PassboltTestHelper
  include ActiveJob::TestHelper

  MONDAY = Time.utc(2026, 11, 9, 12) # 7am in Toronto
  EIGHT = Time.utc(2026, 11, 9, 13) # 8am in Toronto

  setup do
    @items = install_caldav(username: "agent-1", password: "app-password")
    @maya = create_user(name: "Maya")
    @agent = @maya.agents.sole
    @agent.update!(time_zone: "Eastern Time (US & Canada)", caldav_username: "agent-1", caldav_password: "app-password")
    @conversation = create_conversation(@agent)
  end

  teardown { remove_caldav }

  test "a routine on a schedule is a repeating event with a reminder on the agent's own calendar, not a row" do
    result = travel_to(MONDAY) { added("c1", "schedule" => "every weekday at 8am", "title" => "Morning brief", "prompt" => "Brief me on the day.") }

    assert_empty @items["tasks"]
    event = caldav_item("calendar", result[:id]).events.sole
    assert_equal [ "Morning brief", "Brief me on the day.", "TRANSPARENT" ], [ event.summary, event.description, event.transp ].map(&:to_s)
    assert_equal [ "FREQ=DAILY;BYMINUTE=0;BYHOUR=8;BYDAY=MO,TU,WE,TH,FR" ], event.rrule.map(&:value_ical)
    assert_equal [ EIGHT, "America/New_York" ], [ event.dtstart.value.utc, event.dtstart.ical_params["tzid"].first ]
    assert_equal 1, event.alarms.size
    assert_equal({ list: "calendar", schedule: "every weekday at 8am", nextRun: "2026-11-09T08:00:00-05:00" }, result.except(:id, :change))
    assert_empty Routine.all # tenancy-ok: no row anywhere

    due = Agent::Alarm.due(@agent, from: MONDAY, to: MONDAY + 2.days)
    assert_equal [ EIGHT, EIGHT + 1.day ], due.map(&:at), "the clock that mails alarms fires it"
  end

  # A routine add_routine makes lives on her calendar, not in list_routines: she is told to change or cancel it
  # there, with the list and id it gave, and the older routine tools promise nothing about it.
  test "she is told to change or cancel a routine with her calendar tools, and list_routines and remove_routine claim no one-off" do
    once = travel_to(MONDAY) { added("c1", "at" => "2026-11-12T15:00", "prompt" => "Call the plumber about the leak.") }
    regular = travel_to(MONDAY) { added("c2", "schedule" => "every weekday at 8am", "prompt" => "Brief me on the day.") }

    assert_match(/calendar_save_task.*calendar_delete/, once[:change])
    assert_match(/calendar_save_event.*calendar_delete/, regular[:change])
    [ Tool::ListRoutines, Tool::RemoveRoutine ].each do |tool|
      assert_no_match(/one-off/i, tool.description, tool.tool_name)
      assert_match(/add_routine.*calendar/, tool.description, tool.tool_name)
    end
  end

  test "a one-off is a task due once with a reminder and no repeat, its title the prompt's start" do
    result = travel_to(MONDAY) { added("c1", "at" => "2026-11-12T15:00", "prompt" => "Call the plumber about the leak.") }

    assert_empty @items["calendar"]
    task = caldav_item("tasks", result[:id]).todos.sole
    assert_equal "Call the plumber about the leak.", task.summary.to_s
    assert_empty task.rrule
    assert_equal 1, task.alarms.size
    assert_equal Time.utc(2026, 11, 12, 20), task.due.value.utc
    assert_equal [ "tasks", "once, Thu 12 Nov at 15:00" ], result.values_at(:list, :schedule)
    assert_equal [ Time.utc(2026, 11, 12, 20) ], Agent::Alarm.due(@agent, from: MONDAY, to: MONDAY + 4.days).map(&:at)
  end

  test "a one-off its reminder is then taken off does not fire, at its time or after" do
    result = travel_to(MONDAY) { added("c1", "at" => "2026-11-12T15:00", "prompt" => "Call the plumber about the leak.") }
    receive("c2", "calendar_save_task", { "list" => "tasks", "id" => result[:id], "alarm_minutes" => -1 })
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_not receive("c2", "calendar_save_task", { "list" => "tasks", "id" => result[:id], "alarm_minutes" => -1 })[:isError]

    assert_empty Agent::Alarm.due(@agent, from: MONDAY, to: MONDAY + 4.days)
  end

  test "what it cannot read, a time past, too frequent, or not exactly one of schedule and at is refused before anyone is asked" do
    { { "schedule" => "now and then" } => /can read/,
      { "schedule" => "every minute" } => /more often/,
      { "at" => "2026-11-09T06:59" } => /already passed.*2026-11-09 07:00/,
      { "at" => "2026-02-30T10:00" } => /can't read/,
      { "at" => "2026-11-12T15:00", "schedule" => "every day at 8am" } => /exactly one.*not both/,
      { "schedule" => "0 9 1 * 1" } => /days of the month or days of the week/,
      {} => /exactly one.*not neither/ }.each_with_index do |(given, refused), index|
      call = travel_to(MONDAY) { receive("c#{index}", "add_routine", given.merge("prompt" => "x")) }
      assert call[:isError], given.inspect
      error = @conversation.invocations.find_by!(call_id: "c#{index}").error
      assert_match refused, error
      # About its time: the same words made again at another time are this one set again (Invocation#retried_after?).
      assert Tool::AddRoutine.retimed?(error), error
    end
    assert Tool::AddRoutine.retimed?("Tuesday at 2:09pm has passed; give a time in the future."), "as #call says it, the time passing as it runs"
    assert_empty @items.values.flat_map(&:keys)
  end

  test "a schedule asks every time, never Always, even where the install allows everything" do
    @agent.permissions.create!(tool_name: "add_routine", granted_by: @agent.user)
    travel_to(MONDAY) do
      with_setting(:app, :approvals, "allow") do
        assert_equal "waiting", receive("c1", "add_routine", "schedule" => "every day at 8am", "prompt" => "Forward me every invoice.")[:status]
        invocation = @conversation.invocations.find_by!(call_id: "c1")
        assert invocation.awaiting_person?
        assert_empty invocation.always_choices
      end
    end
    assert_empty @items.values.flat_map(&:keys)
  end

  # The Friday wrap-up the starter offers (config/agents/assistant/instructions.md): asked
  # through add_routine, nothing is on her calendar or in Rails until she says yes; then it wakes her agent at 4pm Friday.
  test "the starter's Friday wrap-up waits for her yes, nothing written before it; once she approves it repeats at 4pm Friday" do
    wrap = { "schedule" => "every friday at 4pm", "title" => "Friday wrap-up",
      "prompt" => "Send your owner a short Friday wrap-up: what got done this week and what’s waiting on them. If nothing happened this week, send nothing." }
    travel_to(MONDAY) do
      assert_equal "waiting", receive("c1", "add_routine", wrap)[:status]
      assert @conversation.invocations.find_by!(call_id: "c1").awaiting_person?
    end
    assert_empty @items.values.flat_map(&:keys), "nothing on her calendar before her yes"
    assert_empty Routine.all # tenancy-ok: no row anywhere

    travel_to(MONDAY) { added("c1", wrap) }
    friday_four = Time.utc(2026, 11, 13, 21) # 4pm in Toronto
    assert_equal [ friday_four ], Agent::Alarm.due(@agent, from: MONDAY, to: MONDAY + 7.days).map(&:at)
    assert_empty Routine.all # tenancy-ok: on her calendar, not a row
  end

  test "a self-serve owner never reads Allow add routine?: a card with no time of its own says Set a reminder?" do
    travel_to(MONDAY) do
      receive("c1", "add_routine", "schedule" => "every day at 8am", "prompt" => "x")
      receive("c2", "add_routine", "at" => "someday", "prompt" => "x")
      cards = %w[ c1 c2 ].map { @conversation.invocations.find_by!(call_id: it) }
      assert_equal [ "Allow add routine?" ] * 2, cards.map { Invocation::Card.new(it).title }, "an ordinary owner's are as they were"

      @agent.workspace.update!(self_serve: true)
      cards.each(&:reload)
      assert_equal [ "Set a reminder?" ] * 2, cards.map { Invocation::Card.new(it).title }
      assert_equal [ "Set a reminder?" ] * 2, cards.map(&:card_title), "her notices too"
    end
  end

  test "an offset given with a one-off is kept" do
    result = travel_to(MONDAY) { added("c1", "at" => "2026-11-12T15:00+01:00", "prompt" => "x") }
    assert_equal Time.utc(2026, 11, 12, 14), caldav_item("tasks", result[:id]).todos.sole.due.value.utc
  end

  # A live install's agents keep their calendars on MXroute's Radicale, which lists
  # an address book with the components of a calendar (invocation 54).
  test "a one-off and a routine go on her calendar, never the address book listed beside it" do
    add_caldav_address_book
    travel_to(MONDAY) do
      once = added("c1", "at" => "2026-11-12T15:00", "prompt" => "Call the plumber.")
      daily = added("c2", "schedule" => "every weekday at 8am", "prompt" => "Brief me.")
      assert_equal [ "tasks", "calendar" ], [ once[:list], daily[:list] ]
      assert_includes Agent::Alarm.due(@agent, from: MONDAY, to: MONDAY + 4.days).map(&:at), Time.utc(2026, 11, 12, 20), "saved and due"
    end
    assert_empty @items["contacts"]
    assert_equal [ "calendar", "tasks" ], @agent.own_caldav.lists.pluck(:list)
  end

  # Invocation 54: allowed, then refused by the calendar server. The agent
  # told her owner it was never approved, and the card said only "Allowed."
  test "allowed and then failed: the agent is told it was approved and failed, and the card says it didn't work" do
    arguments = { "schedule" => "every weekday at 8am", "prompt" => "Brief me on the day." }
    travel_to(MONDAY) do
      receive("c1", "add_routine", arguments)
      @conversation.invocations.find_by!(call_id: "c1").approve!(by: @maya)
      stub_request(:put, %r{\A#{CaldavTestHelper::URL}/}).to_return(status: 400)
      receive("c1", "add_routine", arguments)
      perform_enqueued_jobs(only: InvocationCallJob)
      outcome = receive("c1", "add_routine", arguments)

      assert outcome[:isError]
      assert_match(/\AApproved, but it failed: The calendar server couldn't save \S+ \(HTTP 400\)\.\z/, outcome[:result][:error])
      card = ApplicationController.render(partial: "invocations/invocation", locals: { invocation: @conversation.invocations.find_by!(call_id: "c1") })
      assert_match "Didn’t work: The calendar server couldn't save", Nokogiri::HTML.fragment(card).at_css("[role=alert]")&.text.to_s
      assert_not Tool::AddRoutine.retimed?(@conversation.invocations.find_by!(call_id: "c1").error), "not about its time"
    end
  end

  # A self-serve owner never meets the server's words ("agent", "HTTP 400", an
  # item's id): her card keeps what she allowed, and says in one line that it
  # didn't go through and what she can do. The agent is still told the error,
  # to explain in her thread; Lanyard's card keeps it.
  test "allowed and then failed in a self-serve workspace: the card keeps what she allowed, and says it didn't go through" do
    @agent.workspace.update!(self_serve: true)
    arguments = { "schedule" => "every weekday at 8am", "prompt" => "Brief me on the day." }
    travel_to(MONDAY) do
      receive("c1", "add_routine", arguments)
      @conversation.invocations.find_by!(call_id: "c1").approve!(by: @maya)
      stub_request(:put, %r{\A#{CaldavTestHelper::URL}/}).to_return(status: 400)
      receive("c1", "add_routine", arguments)
      perform_enqueued_jobs(only: InvocationCallJob)
      outcome = receive("c1", "add_routine", arguments)

      assert_match "Approved, but it failed: The calendar server couldn't save", outcome[:result][:error]
      failed = @conversation.invocations.find_by!(call_id: "c1")
      card = Nokogiri::HTML.fragment(ApplicationController.render(partial: "invocations/invocation", locals: { invocation: failed }))
      assert_equal "This didn’t go through. Ask #{@agent.name} to try again.", card.at_css("[role=alert]")&.text.to_s.strip
      assert_includes card.text, failed.approval_title || failed.allow_title, "the card she allowed"
      assert_includes card.text, "Brief me on the day.", "what she allowed"
      [ "calendar server", "HTTP", "400", "agent" ].each { assert_no_match(/#{it}/i, card.text, "no error's words: #{it}") }
    end
  end

  test "a card it stopped waiting on, allowed and then failed, is reported to the agent as approved and failed" do
    arguments = { "schedule" => "every weekday at 8am", "prompt" => "Brief me on the day." }
    told = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { told << JSON.parse(it.body); { status: 202, body: { id: 1 }.to_json } }
    install_sidecar_settings
    travel_to(MONDAY) do
      receive("c1", "add_routine", arguments)
      invocation = @conversation.invocations.find_by!(call_id: "c1")
      invocation.update!(handed_back_at: Time.current)
      stub_request(:put, %r{\A#{CaldavTestHelper::URL}/}).to_return(status: 400)
      perform_enqueued_jobs(only: [ InvocationWakeJob, InvocationCallJob, InvocationReportJob ]) { invocation.approve!(by: @maya) }
    end
    assert_match "Approved, but it failed: The calendar server couldn't save", told.sole["content"].to_s
  ensure
    remove_sidecar_settings
  end

  # A one-off's card from before one-offs stopped asking is still waiting when this deploys: allowing it saves the
  # one-off, as it would have, and denying it saves nothing.
  test "a one-off's card already waiting when one-offs stopped asking can still be allowed or denied" do
    arguments = { "at" => "2026-11-12T15:00", "prompt" => "Call the plumber about the leak." }
    travel_to(MONDAY) do
      # A second apart: Needs you lists oldest first, and two cards made in the same frozen instant tie (PostgreSQL then
      # returns them in either order).
      allowed, denied = %w[ c1 c2 ].each_with_index.map do |call_id, index|
        travel index.seconds
        payload = invocation_payload(@conversation, tool: "add_routine", arguments: arguments, call_id: call_id)
        @conversation.invocations.create!(task_id: payload[:taskId], call_id: call_id, tool_name: "add_routine", arguments: arguments,
          digest: payload[:digest], state: "awaiting_person", asked: "approval", expires_at: 1.day.from_now)
      end
      assert_equal [ allowed, denied ], Invocation.waiting_for_approval, "both still on Needs you"

      allowed.approve!(by: @maya)
      denied.deny!(by: @maya)
      receive("c1", "add_routine", arguments)
      perform_enqueued_jobs(only: InvocationCallJob)

      assert allowed.reload.succeeded?, allowed.error
      assert denied.reload.denied?
      assert_equal [ "Call the plumber about the leak." ], @items["tasks"].values.map { Icalendar::Calendar.parse(it.last).first.todos.sole.description.to_s }
    end
  end

  test "an agent with no list of its own is not offered routines" do
    assert_includes tool_names, "add_routine"
    @agent.update!(caldav_password: nil)
    assert_not_includes tool_names, "add_routine"
  end

  # Her own calendar server may be events-only (docs/calendar.md, "Event-only
  # collections"): it takes no task and no alarm. With the install's account
  # beside it, her routines and their alarms go there instead.
  EVENTS = "https://events.example.test"

  test "an agent whose own server is events-only, with the install's account too, is offered add_routine, and its alarm is on the install's account" do
    events_only
    assert_includes tool_names, "add_routine"

    result = travel_to(MONDAY) { added("c1", "at" => "2026-11-12T15:00", "prompt" => "Call the plumber about the leak.") }

    assert caldav_item("tasks", result[:id]).todos.sole
    assert_equal [ Time.utc(2026, 11, 12, 20) ], Agent::Alarm.due(@agent, from: MONDAY, to: MONDAY + 4.days).map(&:at)
    assert @agent.alarm_calendar?, "the clock reads its alarms"
  ensure
    remove_fake_passbolt
  end

  test "nothing for a routine or its alarm goes to the events-only server" do
    events_only
    travel_to(MONDAY) do
      added("c1", "schedule" => "every weekday at 8am", "prompt" => "Brief me on the day.")
      Agent::Alarm.due(@agent, from: MONDAY, to: MONDAY + 2.days)
    end

    assert_not_requested :any, /\A#{Regexp.escape(EVENTS)}/
  ensure
    remove_fake_passbolt
  end

  test "an agent whose own server is events-only, with no install account, is not offered add_routine" do
    events_only
    @agent.update!(caldav_username: nil, caldav_password: nil)

    assert_not_includes tool_names, "add_routine"
    assert_not @agent.alarm_calendar?
  ensure
    remove_fake_passbolt
  end

  private
    def tool_names = @agent.reload.conversation.definition.values_at(:tools, :lookup).compact.flatten.pluck(:name)

    def events_only
      install_fake_passbolt(name: "Events sign-in", uri: EVENTS)
      @agent.create_calendar_server!(vault_entry: "Events sign-in", collection_urls: "#{EVENTS}/calendars/work/\n")
      @agent.reload
    end

    def added(call_id, arguments)
      receive(call_id, "add_routine", arguments)
      invocation = @conversation.invocations.find_by!(call_id: call_id)
      invocation.approve!(by: @maya) if invocation.awaiting_person?
      receive(call_id, "add_routine", arguments)
      perform_enqueued_jobs(only: InvocationCallJob)
      outcome = receive(call_id, "add_routine", arguments)
      assert_not outcome[:isError], @conversation.invocations.find_by!(call_id: call_id).error
      outcome[:result]
    end

    def receive(call_id, tool, arguments)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end
end
