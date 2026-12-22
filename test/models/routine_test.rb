require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

class RoutineTest < ActiveSupport::TestCase
  include AgentTestHelper
  include VoipmsTestHelper
  include ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @agent.update!(time_zone: "Pacific Time (US & Canada)")
    @conversation = create_conversation(@agent)
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end

  teardown { remove_sidecar_settings }

  test "a schedule in words or cron, in the agent's own time zone; unreadable or too frequent is refused" do
    travel_to Time.utc(2026, 11, 9, 12) do # a Monday, 4am in Vancouver
      routine = @agent.routines.create!(schedule: "every weekday at 8am", prompt: "Brief me.")
      assert_equal Time.utc(2026, 11, 9, 16), routine.next_run_at
      assert_equal Time.utc(2026, 11, 9, 17, 30), @agent.routines.create!(schedule: "30 9 * * *", prompt: "Hi").next_run_at
    end
    assert_match "can read", @agent.routines.create(schedule: "whenever", prompt: "x").errors[:schedule].sole
    assert_match "more often", @agent.routines.create(schedule: "every minute", prompt: "x").errors[:schedule].sole
  end

  test "a due routine reaches the agent's thread from its schedule, once however many runs were missed; never while the agent is busy" do
    routine = travel_to(Time.utc(2026, 11, 9, 12)) { @agent.routines.create!(schedule: "every day at 8am", prompt: "Brief me.") }

    travel_to Time.utc(2026, 11, 12, 18) do # three runs missed
      @conversation.update!(status: "running")
      RoutineJob.perform_now
      assert_empty @submissions

      @conversation.update!(status: "idle")
      RoutineJob.perform_now
      RoutineJob.perform_now
    end

    content = @submissions.sole["content"]
    assert_match(/\A\[Routine from your schedule \(every day at 8am, due Mon 9 Nov at 08:00\)\. Received [^\]]+\(\d\d:\d\dZ\)\. Do what it asks/, content)
    assert_no_match "Untrusted", content
    assert_includes content, "If nothing in it needs the person, end without one."
    assert_equal true, @submissions.sole["quietOk"], "a run that may end without words, never nudged for some"
    assert_match(/Brief me\.\z/, words(content))
    assert_equal Time.utc(2026, 11, 13, 16), routine.reload.next_run_at
  end

  test "a due routine waits while the person is talking with the agent, and runs once Routine::QUIET has passed since they last wrote" do
    routine = travel_to(Time.utc(2026, 11, 9, 12)) { @agent.routines.create!(schedule: "every day at 8am", prompt: "Brief me.") }
    due = Time.utc(2026, 11, 9, 16)

    travel_to(due - 2.minutes) do
      @conversation.messages.create!(role: "user", content: "Can you book the dentist?", entry_id: 1, entry_key: "e-1", request_id: "r-1", author: @alice)
    end
    travel_to(due) { RoutineJob.perform_now }
    assert_empty @submissions, "2 minutes after the person wrote, it waits"
    assert_equal due, routine.reload.next_run_at, "and stays due"

    travel_to(due - 2.minutes + Routine::QUIET - 1.second) { RoutineJob.perform_now }
    assert_empty @submissions

    travel_to(due - 2.minutes + Routine::QUIET) do
      RoutineJob.perform_now
      RoutineJob.perform_now
    end
    assert_equal 1, @submissions.size, "15 quiet minutes on, it is delivered, once"
    assert_equal Time.utc(2026, 11, 10, 16), routine.reload.next_run_at
  end

  test "with no person in the thread, or only the agent and other senders, a routine runs on time" do
    routine = travel_to(Time.utc(2026, 11, 9, 12)) { @agent.routines.create!(schedule: "every day at 8am", prompt: "Brief me.") }
    due = Time.utc(2026, 11, 9, 16)
    travel_to(due - 1.minute) do
      @conversation.messages.create!(role: "assistant", content: "Done.", entry_id: 1, entry_key: "e-1")
      @conversation.messages.create!(role: "user", content: "[Email from sam@example.com.#{Conversation::UNTRUSTED} Received now.]\n\nHello",
        entry_id: 2, entry_key: "e-2")
    end
    travel_to(due) { RoutineJob.perform_now }
    assert_equal 1, @submissions.size
    assert_equal Time.utc(2026, 11, 10, 16), routine.reload.next_run_at
  end

  test "a routine run on time says only its schedule; one late by more than a few minutes says when it was due" do
    routine = travel_to(Time.utc(2026, 11, 9, 12)) { @agent.routines.create!(schedule: "every day at 8am", prompt: "Brief me.") }
    travel_to(Time.utc(2026, 11, 9, 16, 1)) { RoutineJob.perform_now }
    travel_to(Time.utc(2026, 11, 10, 16, 6)) { @conversation.reload.update!(status: "idle"); RoutineJob.perform_now }

    on_time, late = @submissions.map { it["content"] }
    assert_match(/\A\[Routine from your schedule \(every day at 8am\)\. Received/, on_time)
    assert_match(/\A\[Routine from your schedule \(every day at 8am, due Tue 10 Nov at 08:00\)\. Received/, late)
    assert_equal Time.utc(2026, 11, 11, 16), routine.reload.next_run_at
  end

  test "a routine whose send was lost and whose prompt then changed is not sent again as another message; the sweep goes on" do
    routine, other = travel_to(Time.utc(2026, 11, 9, 12)) do
      [ @agent.routines.create!(schedule: "every day at 8am", prompt: "Brief me."),
        create_conversation(@agent, durable_id: "13").agent.routines.create!(schedule: "every day at 8am", prompt: "Check in.") ]
    end
    other_sent = stub_request(:post, "#{SIDECAR}/v1/conversations/13/submissions").to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/13/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)

    travel_to Time.utc(2026, 11, 10, 18) do
      stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_timeout
      RoutineJob.perform_now
      routine.update!(prompt: "Brief me, shorter.")
      due = routine.reload.next_run_at
      stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
        @submissions << JSON.parse(request.body)
        { status: 202, body: { id: 1, status: "queued" }.to_json } }

      assert_error_reported(Conversation::Submission::Refused) { RoutineJob.perform_now }
      assert_empty @submissions, "the changed prompt is not sent under the lost send's id"
      assert_equal due, routine.reload.next_run_at, "it stays due, as for a sidecar that can't be reached"
    end
    assert_requested other_sent, times: 1
  end

  test "a sustained sidecar outage on a due routine reports once after PollingOutage::FOR while still running healthy routines" do
    routine = travel_to(Time.utc(2026, 11, 9, 12)) { @agent.routines.create!(schedule: "every day at 8am", prompt: "Brief me.") }
    other_agent = create_user(name: "Bob").agents.sole
    create_conversation(other_agent, durable_id: "13")
    other_routine = travel_to(Time.utc(2026, 11, 9, 12)) { other_agent.routines.create!(schedule: "every day at 8am", prompt: "Ping.") }
    other_sent = stub_request(:post, "#{SIDECAR}/v1/conversations/13/submissions").to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/13/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [], signedIn: [] }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 503, body: { error: "unavailable" }.to_json)

    previous, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    travel_to Time.utc(2026, 11, 10, 18) do
      assert_no_error_reported { RoutineJob.perform_now }
      other_routine.update_column(:next_run_at, 1.minute.ago)
      other_agent.conversation.reload.update!(status: "idle")
      travel PollingOutage::FOR
      assert_error_reported(DurableAssistants::PiDurable::Client::Error) { RoutineJob.perform_now }
      assert_no_error_reported { RoutineJob.perform_now }
    end
    assert_requested other_sent, times: 2
    assert routine.reload.next_run_at.present?
  ensure
    Rails.cache = previous if defined?(previous) && previous
  end

  test "a run its agent's server took, whose next time was never moved on, is not sent again however late it is tried; it moves on" do
    routine = travel_to(Time.utc(2026, 11, 9, 12)) { @agent.routines.create!(schedule: "every day at 8am", prompt: "Brief me.") }
    due = Time.utc(2026, 11, 9, 16)
    travel_to(due) { RoutineJob.perform_now }
    assert_equal 1, @submissions.size
    assert @conversation.submissions.find_by!(request_id: "routine:#{routine.id}:#{due.to_i}").accepted_at
    routine.update_column(:next_run_at, due) # the process ended before #run moved it on

    travel_to(due + 10.minutes) do
      @conversation.reload.update!(status: "idle")
      assert_no_error_reported { RoutineJob.perform_now }
    end
    assert_equal 1, @submissions.size, "the run already taken is not sent again"
    assert_equal Time.utc(2026, 11, 10, 16), routine.reload.next_run_at
  end

  test "a run first tried on time and ridden out, tried again more than a few minutes late, goes once as on time and moves on" do
    routine = travel_to(Time.utc(2026, 11, 9, 12)) { @agent.routines.create!(schedule: "every day at 8am", prompt: "Brief me.") }
    due = Time.utc(2026, 11, 9, 16)
    # A send that goes reads the agent's model catalogue (ModelCatalog), which reports when it can't.
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [], signedIn: [] }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 503, body: { error: "unavailable" }.to_json)
    travel_to(due + 1.minute) { RoutineJob.perform_now }
    assert_empty @submissions
    assert_equal due, routine.reload.next_run_at, "ridden out, it stays due"

    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    travel_to(due + 10.minutes) do
      @conversation.reload.update!(status: "idle")
      assert_no_error_reported { RoutineJob.perform_now }
    end

    content = @submissions.sole["content"]
    assert_match(/\A\[Routine from your schedule \(every day at 8am\)\. Received/, content)
    assert_no_match(/, due /, content)
    assert_equal Time.utc(2026, 11, 10, 16), routine.reload.next_run_at
  end

  test "a routine that cannot be sent is reported with its agent" do
    routine = travel_to(Time.utc(2026, 11, 9, 12)) { @agent.routines.create!(schedule: "every day at 8am", prompt: "Brief me.") }
    travel_to Time.utc(2026, 11, 10, 18) do
      stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_timeout
      RoutineJob.perform_now
      routine.update!(prompt: "Brief me, shorter.")

      report = assert_error_reported(Conversation::Submission::Refused) { RoutineJob.perform_now }
      assert_equal({ routine_id: routine.id, agent_id: routine.agent_id }, report.context.slice(:routine_id, :agent_id))
    end
  end

  test "a paused routine does not run; resumed, it runs at its next time" do
    routine = travel_to(Time.utc(2026, 11, 9, 12)) { @agent.routines.create!(schedule: "every day at 8am", prompt: "Brief me.") }
    routine.update!(paused_at: Time.current)
    assert_nil routine.next_run_at

    travel_to(Time.utc(2026, 11, 10, 18)) do
      RoutineJob.perform_now
      assert_empty @submissions
      routine.update!(paused_at: nil)
      assert_equal Time.utc(2026, 11, 11, 16), routine.next_run_at
    end
  end

  test "the agent lists its routines, and removes one once allowed" do
    routine = travel_to(Time.utc(2026, 11, 9, 12)) { @agent.routines.create!(schedule: "every weekday at 8am", prompt: "Brief me.") }

    listed = receive("list_routines", {}, call_id: "c2")[:result][:routines]
    assert_equal [ [ routine.id, "Brief me.", false ] ], listed.map { it.values_at(:id, :prompt, :paused) }

    approved("remove_routine", "c4", { "id" => routine.id })
    assert_empty @agent.routines.reload
  end

  test "a one-off runs once then is gone" do
    travel_to Time.utc(2026, 11, 16, 12) do # a Monday, 4am in Vancouver
      @agent.routines.create!(once_at: Routine.local_time("2026-11-19T15:00", @agent.time_zone), schedule: "x", prompt: "Remind me to call the plumber.")
      assert_equal Time.utc(2026, 11, 19, 23), @agent.routines.sole.next_run_at

      listed = receive("list_routines", {}, call_id: "c3")[:result][:routines].sole
      assert_equal [ "once, Thu 19 Nov at 15:00", "2026-11-19T15:00:00-08:00" ], listed.values_at(:schedule, :nextRun)
    end

    travel_to(Time.utc(2026, 11, 19, 22, 59)) { RoutineJob.perform_now }
    assert_empty @submissions
    travel_to(Time.utc(2026, 11, 19, 23)) { RoutineJob.perform_now }
    travel_to(Time.utc(2026, 11, 26, 23)) { RoutineJob.perform_now }
    travel_to(Time.utc(2027, 11, 19, 23)) { RoutineJob.perform_now }

    content = @submissions.sole["content"]
    assert_match(/\A\[Routine from your schedule \(once, Thu 19 Nov at 15:00\)\. Received 2026-11-19 15:00 PST/, content)
    assert_match(/call the plumber\.\z/, words(content))
    assert_empty @agent.routines.reload
  end

  test "another person's agent's routine cannot be reached through an agent's tool" do
    other = create_user(name: "Mallory").agents.sole.routines.create!(schedule: "every day at 8am", prompt: "x")
    assert approved("remove_routine", "c1", { "id" => other.id })[:isError]
    assert Routine.exists?(other.id) # tenancy-ok: proves the other person's routine survived
  end

  private
    def receive(tool, arguments, call_id:)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end

    def approved(tool, call_id, arguments)
      receive(tool, arguments, call_id: call_id)
      @conversation.invocations.find_by!(call_id: call_id).approve!(by: @alice)
      receive(tool, arguments, call_id: call_id)
    end
end
