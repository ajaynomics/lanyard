require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

class ConcourseListenJobTest < ActiveJob::TestCase
  include AgentTestHelper
  include ConcourseTestHelper

  setup do
    install_sidecar_settings
    @concourse_agent = create_concourse_agent(create_user.agents.sole)
    @conversation = create_conversation(@concourse_agent.agent)
    stub_concourse_session
  end

  teardown { remove_sidecar_settings }

  test "a quarter hour of listening, then it listens again shortly" do
    @concourse_agent.update!(checked_at: Time.current)
    polls = stub_request(:get, "#{ORIGIN}/api/events?limit=100&wait=25").to_return do
      travel ConcourseAgent::LISTEN_FOR + 1.second # the poll waited; the quarter hour is up
      { status: 200, body: { "events" => [], "cursor" => 0, "more" => false, "oldest" => 1 }.to_json }
    end
    ConcourseListenJob.perform_now(@concourse_agent)
    assert_requested polls, times: 1
    assert_enqueued_with(job: ConcourseListenJob, args: [ @concourse_agent ], at: ConcourseListenJob::RECONNECT.from_now)
  end

  test "a failed read waits before trying again; an agent taken off Concourse stops; a sustained Concourse outage reports once" do
    @concourse_agent.update!(checked_at: Time.current)
    stub_concourse(:get, "api/events?limit=100&wait=25", { error: "busy" }, status: 503)
    freeze_time do
      with_cache do
        assert_nothing_raised { ConcourseListenJob.perform_now(@concourse_agent) }
        assert_enqueued_with(job: ConcourseListenJob, args: [ @concourse_agent ], at: ConcourseListenJob::AFTER_FAILURE.from_now)

        travel PollingOutage::FOR
        assert_error_reported(DurableAssistants::Concourse::Client::Error) { ConcourseListenJob.perform_now(@concourse_agent) }
        assert_no_error_reported { ConcourseListenJob.perform_now(@concourse_agent) }
      end
    end

    clear_enqueued_jobs
    @concourse_agent.destroy!
    ConcourseListenJob.perform_now(@concourse_agent)
    assert_no_enqueued_jobs only: ConcourseListenJob
  end

  test "an agent whose credentials fail stops listening; the minute's sweep starts it again once they work" do
    @concourse_agent.update!(checked_at: Time.current, check_error: "Concourse refused these credentials.")
    stub_concourse(:get, "api/events?limit=100&wait=25", { error: "unauthorized" }, status: 401)

    ConcourseListenJob.perform_now(@concourse_agent)

    assert_no_enqueued_jobs only: ConcourseListenJob
  end

  test "its agent restarting for a deploy is logged and listened for again after a wait; only five minutes of it in a row fails the job" do
    @concourse_agent.update!(checked_at: Time.current)
    @conversation.peer_tasks.create!(concourse_agent: @concourse_agent, task_id: "task-1", peer: "acme/peer", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    stub_concourse(:get, "api/events?limit=100&wait=25",
      { events: [ { id: 1, type: "status", task_id: "task-1" } ], cursor: 1, more: false, oldest: 1 })
    stub_concourse(:get, "api/tasks/task-1",
      concourse_task(id: "task-1", state: "TASK_STATE_COMPLETED", caller: "acme/assistant",
        status_message: [ "a-1", "Done." ]))

    freeze_time do
      with_cache do
        stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 422, body: { error: "invalid_request" }.to_json)
        assert_raises(DurableAssistants::PiDurable::Client::Error, "a refusal is no blip: it fails at once") do
          ConcourseListenJob.perform_now(@concourse_agent)
        end

        stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 503, body: { error: "agent_unavailable" }.to_json)
        assert_nothing_raised { ConcourseListenJob.perform_now(@concourse_agent) }
        assert_enqueued_with(job: ConcourseListenJob, args: [ @concourse_agent ], at: ConcourseListenJob::AFTER_FAILURE.from_now)

        travel PollingOutage::FOR
        assert_error_reported(DurableAssistants::PiDurable::Client::Error) { ConcourseListenJob.perform_now(@concourse_agent) }
        assert_no_error_reported { ConcourseListenJob.perform_now(@concourse_agent) }
      end
    end
  end

  test "one listener per agent: another is discarded, not queued, and its lock outlasts a listen" do
    assert_equal :discard, ConcourseListenJob.concurrency_on_conflict
    assert_operator ConcourseListenJob.concurrency_duration, :>, ConcourseAgent::LISTEN_FOR
  end

  test "a ring shares the listener's lock and waits for it; one rung after its pushes stopped listens on as a listener" do
    assert_equal ConcourseListenJob.new(@concourse_agent).concurrency_key, ConcourseRingJob.new(@concourse_agent).concurrency_key
    assert_equal :block, ConcourseRingJob.concurrency_on_conflict
    assert_equal :discard, ConcourseListenJob.concurrency_on_conflict

    @concourse_agent.update!(checked_at: Time.current)
    stub_request(:get, "#{ORIGIN}/api/events?limit=100&wait=25").to_return do
      travel ConcourseAgent::LISTEN_FOR + 1.second
      { status: 200, body: { "events" => [], "cursor" => 0, "more" => false, "oldest" => 1 }.to_json }
    end
    ConcourseRingJob.perform_now(@concourse_agent)
    assert_enqueued_with(job: ConcourseListenJob, args: [ @concourse_agent ], at: ConcourseListenJob::RECONNECT.from_now)
    assert_no_enqueued_jobs only: ConcourseRingJob
  end

  test "the minute's sweep starts a listener for each connected agent" do
    @concourse_agent.update!(checked_at: Time.current)
    create_concourse_agent(create_user(name: "Bob").agents.sole) # never connected

    ConcourseSweepJob.perform_now

    assert_enqueued_jobs 1, only: ConcourseListenJob
    assert_enqueued_with(job: ConcourseListenJob, args: [ @concourse_agent ])
  end

  private
    # The test environment's cache keeps nothing; production's does.
    def with_cache
      previous, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = previous
    end
end
