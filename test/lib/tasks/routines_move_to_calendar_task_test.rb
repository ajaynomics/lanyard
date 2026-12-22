require "test_helper"
require "rake"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/caldav_test_helper"

# Row 10: routines:move_to_calendar moves the routines kept as rows before
# add_routine wrote them to her calendar onto each agent's own task list, as
# a task with an alarm, through her own calendar login. By default it only
# counts them. No row is deleted: once the calendar server has its task, and
# it is read back, the row is paused, so RoutineJob never fires it as well as
# her alarm; one that can't be written stays as it was, and RoutineJob goes on
# firing it. The calendar server is a stand-in (CaldavTestHelper).
class RoutinesMoveToCalendarTaskTest < ActiveSupport::TestCase
  include AgentTestHelper, CaldavTestHelper

  EASTERN = "Eastern Time (US & Canada)"
  NOW = Time.utc(2026, 12, 9, 15, 0) # 10:00 in Toronto, a Wednesday

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("routines:move_to_calendar")
    @items = install_caldav
    travel_to NOW
    @maya = create_user(name: "Maya").agents.sole
    @maya.update!(time_zone: EASTERN, caldav_username: "agent-1", caldav_password: "app-password")
    @briefing = @maya.routines.create!(schedule: "every weekday at 8am", prompt: "Brief me on the day.")
    @once = @maya.routines.create!(once_at: Time.utc(2026, 12, 10, 20, 0), prompt: "Remind me to call the vet.")
    @paused = @maya.routines.create!(schedule: "every monday at 9am", prompt: "Plan the week.", paused_at: NOW)
    @theo = create_user(name: "Theo").agents.sole # no calendar of his own
    @theo.routines.create!(schedule: "every day at 6pm", prompt: "Check the post.")
  end

  teardown do
    travel_back
    remove_caldav
  end

  test "by default it counts each agent's routines and writes nothing" do
    out = run_task

    assert_match(/Agent #{@maya.id}: 3 routines \(1 once, 1 paused\): would move 3, refuse 0 \(CONFIRM=1 moves them\)/, out)
    assert_match(/Agent #{@theo.id}: 1 routine \(0 once, 0 paused\): would move 0, refuse 1: no calendar of her own/, out)
    assert_not_requested :put, /caldav/
    assert_equal 4, Routine.count # tenancy-ok: every agent's rows
  end

  test "confirmed, each routine is a task with an alarm on her own task list, and its row stays, paused" do
    @theo.routines.destroy_all
    out = run_task(confirm: "1")

    assert_match(/Agent #{@maya.id}: moved 3, kept 0, refused 0/, out)
    assert_equal 3, @maya.routines.reload.size
    assert @maya.routines.all?(&:paused?)
    tasks = @items["tasks"].values.map { Icalendar::Calendar.parse(it.last).first.todos.sole }.index_by { it.description.to_s }

    briefing = tasks.fetch("Brief me on the day.")
    assert_equal "Brief me on the day.", briefing.summary.to_s
    assert_equal Time.utc(2026, 12, 10, 13, 0), briefing.due.value.utc, "Thursday 8am in Toronto, its next run"
    assert_equal "America/New_York", briefing.due.ical_params["tzid"].first, "8am stays 8am across a change of clocks"
    assert_equal %w[ BYDAY=MO,TU,WE,TH,FR BYHOUR=8 BYMINUTE=0 FREQ=DAILY ], briefing.rrule.sole.value_ical.split(";").sort
    assert_equal [ "DISPLAY" ], briefing.alarms.map { it.action.to_s }

    once = tasks.fetch("Remind me to call the vet.")
    assert_equal Time.utc(2026, 12, 10, 20, 0), once.due.value.utc
    assert_empty once.rrule

    paused = tasks.fetch("Plan the week.")
    assert_equal [ "NONE" ], paused.alarms.map { it.action.to_s }, "kept, with an alarm that never fires"

    fired = Agent::Alarm.due(@maya, from: NOW, to: NOW + 2.days).map { [ it.at.utc, it.item.description.to_s ] }
    assert_equal [ [ Time.utc(2026, 12, 10, 13, 0), "Brief me on the day." ], [ Time.utc(2026, 12, 10, 20, 0), "Remind me to call the vet." ],
      [ Time.utc(2026, 12, 11, 13, 0), "Brief me on the day." ] ], fired, "the clock that reads her alarms fires them, the briefing each weekday; the paused one stays quiet"
  end

  test "an agent with no calendar of her own keeps her routines, saying why" do
    out = run_task(confirm: "1", expect_failure: true)

    assert_match(/Agent #{@maya.id}: moved 3, kept 0, refused 0/, out)
    assert_match(/Agent #{@theo.id}: moved 0, kept 0, refused 1: no calendar of her own/, out)
    assert_not @theo.routines.sole.paused?
  end

  test "a one-off whose time has passed, not yet run, stays a row for RoutineJob to run" do
    travel_to(Time.utc(2026, 12, 10, 20, 5)) do
      out = run_task(confirm: "1", expect_failure: true)

      assert_match(/Agent #{@maya.id}: moved 2, kept 0, refused 1: its time has passed; RoutineJob runs it/, out)
      assert_equal [ @once.id ], @maya.routines.active.pluck(:id)
    end
  end

  test "a calendar write that fails keeps the row, and RoutineJob still has it" do
    stub_request(:put, /caldav/).to_return(status: 503)

    out = run_task(confirm: "1", expect_failure: true)

    assert_match(/Agent #{@maya.id}: moved 0, kept 3, refused 0/, out)
    assert_equal [ @briefing, @once ].map(&:id).sort, @maya.routines.active.pluck(:id).sort
    assert_empty @items["tasks"]
  end

  test "a task the server says it saved but can't give back is not counted moved, and its row goes on running" do
    stub_request(:put, /caldav/).to_return(status: 201)

    out = run_task(confirm: "1", expect_failure: true)

    assert_match(/Agent #{@maya.id}: moved 0, kept 3, refused 0/, out)
    assert_equal [ @briefing, @once ].map(&:id).sort, @maya.routines.active.pluck(:id).sort
  end

  test "a task read back as some other item is kept to try again, not refused, and its row goes on running" do
    stub_request(:put, /caldav/).to_return do |request|
      caldav_put "tasks", URI(request.uri.to_s).path.split("/").last.delete_suffix(".ics"), request.body.sub(/^UID:.*$/, "UID:someone-else")
      { status: 201 }
    end

    out = run_task(confirm: "1", expect_failure: true)

    assert_match(/Agent #{@maya.id}: moved 0, kept 3, refused 0: its task was written but not read back/, out)
    assert_equal [ @briefing, @once ].map(&:id).sort, @maya.routines.active.pluck(:id).sort
  end

  test "run again after a write that landed unanswered, it writes no second task and the row is paused" do
    landed = 0
    unanswered = stub_request(:put, /caldav/).to_return do |request|
      caldav_put "tasks", URI(request.uri.to_s).path.split("/").last.delete_suffix(".ics"), request.body
      landed += 1
      { status: 504 }
    end
    assert_match(/moved 0, kept 3/, run_task(confirm: "1", expect_failure: true))
    assert_equal 3, landed
    assert_equal 2, @maya.routines.active.count

    remove_request_stub(unanswered)
    assert_match(/Agent #{@maya.id}: moved 3, kept 0, refused 0/, run_task(confirm: "1", expect_failure: true))
    assert_equal 3, @items["tasks"].size
    assert_empty @maya.routines.active
  end

  test "a moved routine is never due for RoutineJob, so its alarm alone fires; one not moved still is" do
    run_task(confirm: "1", expect_failure: true)

    travel_to(Time.utc(2026, 12, 11, 0, 0)) do # after 8am Thursday in Toronto, and Theo's 6pm Wednesday
      assert_equal @theo.routines.pluck(:id), Routine.due.pluck(:id) # tenancy-ok: every agent's due routines
    end
  end

  private
    def run_task(confirm: nil, expect_failure: false)
      before = ENV["CONFIRM"]
      ENV["CONFIRM"] = confirm
      exit_error = nil
      out, = capture_io do
        if expect_failure
          exit_error = assert_raises(SystemExit) { Rake::Task["routines:move_to_calendar"].execute }
        else
          Rake::Task["routines:move_to_calendar"].execute
        end
      end
      assert_not exit_error.success? if expect_failure
      out
    ensure
      ENV["CONFIRM"] = before
    end
end
