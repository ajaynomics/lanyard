require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Against a real Solid Queue database: her answer back's parts all go from its
# one job (Voipms.send_text), and an approval's ask to the same agent's people,
# queued meanwhile, is held until that job is done, so it lands after the
# reply's last part, never among them. Live on a live install, an ask landed in the
# middle of a reply sent in parts.
class AgentTextsOrderTest < ActiveSupport::TestCase
  include AgentTestHelper

  # Built before the test's transaction opens, so its tables are committed;
  # what each test writes to it is rolled back with the rest.
  def before_setup
    @path = Rails.root.join("tmp/agent-texts-order-test-#{Process.pid}.sqlite3").to_s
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
    @adapters = [ AnswerBackJob, ApprovalTextJob ].index_with(&:queue_adapter)
    @adapters.each_key { it.queue_adapter = :solid_queue }
    @agent = create_user(name: "Ines").agents.sole
    @conversation = create_conversation(@agent)
  end

  teardown { @adapters.each { |job, adapter| job.queue_adapter = adapter } }

  test "an ask queued while her reply's job holds the agent waits until that job is done; another agent's does not" do
    submission = @conversation.submissions.create!(request_id: "text:#{@agent.id}:900", input_digest: "d", payload_digest: "d",
      definition_digest: "d", answer_back: { "via" => "Text", "to" => "6045550199" })
    reply = @conversation.messages.create!(entry_key: "e-1", entry_id: 1, role: "assistant", content: "Ten lines of an answer.")

    AnswerBackJob.perform_later(submission, reply)
    ApprovalTextJob.perform_later(approval_text(@agent), "ask")
    reply_job, ask_job = SolidQueue::Job.order(:id).to_a

    assert SolidQueue::ReadyExecution.exists?(job_id: reply_job.id), "her reply goes"
    assert ask_job.blocked?, "the ask waits on her reply"

    other = create_user(name: "Robin").agents.sole
    ApprovalTextJob.perform_later(approval_text(other), "ask")
    assert_not SolidQueue::Job.order(:id).last.blocked?, "another agent's ask goes"

    reply_job.unblock_next_blocked_job # as Solid Queue does when her reply's job is done
    assert_not ask_job.reload.blocked?, "then the ask goes"
    assert SolidQueue::ReadyExecution.exists?(job_id: ask_job.id)
  end

  private
    def approval_text(agent)
      conversation = agent.conversation || create_conversation(agent, durable_id: "a#{agent.id}")
      invocation = conversation.invocations.create!(task_id: "7", call_id: "c-#{agent.id}", tool_name: "send_email", digest: "d",
        arguments: { "to" => [ "robin@example.com" ], "subject" => "Hi", "body" => "Hello." }, state: "awaiting_person",
        expires_at: 1.hour.from_now)
      ApprovalText.create!(invocation:, user: agent.user, agent:, code: "4136", version: "v1", expires_at: 30.minutes.from_now)
    end
end
