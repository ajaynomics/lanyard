require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/mcp_test_helper"
require_relative "../../config/job_role"

# Against a real Solid Queue database: a call whose job never began is
# queued again only when Solid Queue no longer holds a job that may run it
# (Invocation#wait_for_job, #238).
class InvocationCallJobTest < ActiveSupport::TestCase
  include AgentTestHelper
  include McpTestHelper

  # Built before the test's transaction opens, so its tables are committed;
  # what each test writes to it is rolled back with the rest.
  def before_setup
    @path = Rails.root.join("tmp/invocation-call-job-test-#{Process.pid}.sqlite3").to_s
    queue = ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "queue", adapter: "sqlite3", database: @path)
    ActiveRecord::Migration.suppress_messages do
      ActiveRecord::Tasks::DatabaseTasks.with_temporary_connection(queue) { load Rails.root.join("db/queue_schema.rb") }
    end
    SolidQueue::Record.establish_connection(queue)
    super
  end

  def after_teardown
    super
    SolidQueue::Record.remove_connection
    FileUtils.rm_f(Dir["#{@path}*"])
  end

  setup do
    @adapter, InvocationCallJob.queue_adapter = InvocationCallJob.queue_adapter, :solid_queue
    @alice = create_user(name: "Alice")
    @conversation = create_conversation(@alice.agents.sole)
    create_mcp_server(@alice.agents.sole, tools: [ mcp_tool("search", annotations: { readOnlyHint: true }) ])
  end

  teardown { InvocationCallJob.queue_adapter = @adapter }

  test "its job is queued on the calls queue, and is held until it finishes or fails" do
    receive("toolu_1")
    invocation = @conversation.invocations.sole
    job = SolidQueue::Job.sole
    assert_equal "calls", job.queue_name
    assert InvocationCallJob.queued?(invocation)

    job.update!(finished_at: Time.current)
    assert_not InvocationCallJob.queued?(invocation), "finished"
    job.update!(finished_at: nil)
    SolidQueue::FailedExecution.create!(job: job, error: { exception_class: "SolidQueue::Processes::ProcessPrunedError", message: "x", backtrace: [] })
    assert_not InvocationCallJob.queued?(invocation), "failed, as when its worker died"
  end

  test "another call's job is not this one's" do
    receive("toolu_1")
    first = @conversation.invocations.sole
    SolidQueue::Job.delete_all
    receive("toolu_2")
    assert_not InvocationCallJob.queued?(first)
  end

  test "a call whose job is gone before it began is queued again, once while that one waits" do
    receive("toolu_1")
    invocation = @conversation.invocations.sole
    SolidQueue::Job.delete_all # lost on the way, before it began

    travel(Invocation::RUN_LIMIT - 1.minute) { receive("toolu_1") }
    assert_equal 0, SolidQueue::Job.count, "too soon to look"
    travel Invocation::RUN_LIMIT + 1.minute do
      assert_equal "waiting", receive("toolu_1")[:status]
      assert_equal 1, SolidQueue::Job.count
      receive("toolu_1")
      assert_equal 1, SolidQueue::Job.count, "not again while that one waits"
    end
    assert invocation.reload.running?
    assert_nil invocation.started_at
  end

  # A server can take minutes to answer, and every workspace's calls share these threads.
  test "a workspace with three calls running leaves a thread for another's, however many more it has waiting" do
    5.times { receive("toolu_#{it}") }
    receive("toolu_bob", conversation: bobs_conversation)

    running = claim_for_the_calls_worker
    assert_equal 3, running.count { workspace_of(it) == @conversation.workspace }, "no fewer at once than before, and no more"
    assert_equal 1, running.count { workspace_of(it) == bobs_conversation.workspace }, "his waits for none of hers"
  end

  test "a workspace's next call begins when one of its three ends, and no sooner" do
    4.times { receive("toolu_#{it}") }
    running = claim_for_the_calls_worker
    assert_empty claim_for_the_calls_worker
    waiting = @conversation.invocations.order(:id).last
    assert InvocationCallJob.queued?(waiting), "it still has its job, so it is not queued a second time"

    running.first.failed_with(RuntimeError.new("x"))
    assert_equal [ waiting ], claim_for_the_calls_worker.map { invocation_of(it) }
  end

  # Solid Queue forgets who holds a place once this passes, and would then let the workspace begin three more.
  test "a call's place is kept for longer than it can wait and run" do
    assert_operator InvocationCallJob.concurrency_duration, :>, Invocation::QUEUE_LIMIT + Invocation::RUN_LIMIT
  end

  private
    def bobs_conversation
      @bobs_conversation ||= create_user(name: "Bob").agents.sole.then do |agent|
        create_mcp_server(agent, tools: [ mcp_tool("search", annotations: { readOnlyHint: true }) ])
        create_conversation(agent)
      end
    end

    # What production's worker for the calls queue would be running, with all its threads free.
    def claim_for_the_calls_worker
      @worker ||= SolidQueue::Process.create!(kind: "Worker", name: "calls", pid: 1, last_heartbeat_at: Time.current)
      threads = DurableAssistants::JobRole.workers("production").find { it["queues"] == "calls" }.fetch("threads")
      SolidQueue::ReadyExecution.claim("calls", threads - @worker.claimed_executions.count, @worker.id).to_a
    end

    def invocation_of(claimed) = GlobalID::Locator.locate(claimed.job.arguments["arguments"].sole["_aj_globalid"])
    def workspace_of(claimed) = invocation_of(claimed).workspace

    def receive(call_id, conversation: @conversation)
      payload = invocation_payload(conversation, tool: "mcp__wiki__search", arguments: {}, call_id: call_id)
      Invocation.receive(conversation, task_id: payload[:taskId], call_id: call_id, tool: "mcp__wiki__search",
        arguments: {}, digest: payload[:digest]).deep_symbolize_keys
    end
end
