require "test_helper"
require "rake"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/concourse_test_helper"

# concourse:follow_again, the one-time pass for sent tasks ended before their
# answers arrived (Lanyard GlitchTip #2612): it lists the named ones and what
# each has delivered, and follows them again only with CONFIRM=yes.
class ConcourseFollowAgainTaskTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ConcourseTestHelper

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("concourse:follow_again")
    install_sidecar_settings
    @agent = create_user.agents.sole
    @concourse_agent = create_concourse_agent(@agent)
    stub_concourse_session
    stub_request(:post, "#{SIDECAR}/v1/conversations").to_return(status: 201, body: { id: "c-thread" }.to_json)
    @submissions = stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/[^/]+/submissions\z}).to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    @lost = create_conversation(@agent, durable_id: "12").peer_tasks.create!(concourse_agent: @concourse_agent, task_id: "task-9",
      peer: "acme/travel", direction: "outbound", state: "TASK_STATE_COMPLETED", notes_followed: true, delivered_ids: [ "a-1" ])
    task = concourse_task(id: "task-9", state: "TASK_STATE_COMPLETED", caller: "acme/assistant", status_message: [ "a-2", "Booked the 9:40." ])
    @stamp = task.dig("status", "timestamp")
    stub_concourse(:get, "api/tasks/task-9", task)
  end

  teardown { remove_sidecar_settings }

  test "it lists each named sent task and what it has delivered, and follows none unless confirmed" do
    out = run_task(TASKS: "task-9,task-unknown")

    assert_match(/^Task task-9 \(TASK_STATE_COMPLETED\): 1 delivered; would follow it again \(CONFIRM=yes does\)$/, out)
    assert_match(/^Task task-unknown: no sent task here by that id$/, out)
    assert_not_requested @submissions
    assert_equal [ "a-1" ], @lost.reload.delivered_ids
  end

  test "confirmed, it follows each again, its answer arrives, and it says what each delivered before and after" do
    out = run_task(TASKS: "task-9", CONFIRM: "yes")

    assert_match(/^Task task-9 \(TASK_STATE_COMPLETED\): 1 delivered, now 3$/, out)
    assert_requested @submissions, times: 1
    assert_includes @lost.reload.delivered_ids, @stamp
  end

  test "it names the tasks or does nothing" do
    error = assert_raises(SystemExit) { run_task(TASKS: "") }
    assert_not error.success?
  end

  private
    # The one capture_io: a capture inside another deadlocks under Minitest's parallel executor.
    def run_task(env)
      with_env("TASKS" => env[:TASKS], "CONFIRM" => env[:CONFIRM]) do
        out, = capture_io { Rake::Task["concourse:follow_again"].execute }
        out
      end
    end

    def with_env(values)
      previous = values.keys.index_with { ENV[it] }
      values.each { |key, value| ENV[key] = value }
      yield
    ensure
      previous.each { |key, value| ENV[key] = value }
    end
end
