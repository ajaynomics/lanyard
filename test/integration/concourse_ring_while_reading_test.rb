require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

# Against a real Solid Queue database: Concourse rings (ConcoursePushesController)
# while a read of the agent's event log still holds its lock, after that read's
# last look. Discarded, its event waited for the five-minute sweep; live on
# Lanyard, about one ring in five was (250 rings, 201 reads in 48 hours).
class ConcourseRingWhileReadingTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ConcourseTestHelper

  # Built before the test's transaction opens, so its tables are committed;
  # what each test writes to it is rolled back with the rest.
  def before_setup
    @path = Rails.root.join("tmp/concourse-ring-test-#{Process.pid}.sqlite3").to_s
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
    @adapters = [ ConcourseListenJob, *ConcourseListenJob.descendants ].index_with(&:queue_adapter)
    @adapters.each_key { it.queue_adapter = :solid_queue }
    @concourse_agent = create_concourse_agent(create_user.agents.sole, checked_at: Time.current, push_token: "a" * 32)
  end

  teardown { @adapters.each { |job, adapter| job.queue_adapter = adapter } }

  test "a ring while a read holds the agent waits for that read to end, then reads" do
    ring
    reading = SolidQueue::Job.sole
    assert SolidQueue::ReadyExecution.exists?(job_id: reading.id), "the first ring reads"

    ring
    rung = SolidQueue::Job.where.not(id: reading.id).take
    assert rung&.blocked?, "the next waits for it, never dropped"

    other = create_concourse_agent(create_user(name: "Bob").agents.sole, checked_at: Time.current, push_token: "b" * 32)
    ring(other, token: "b" * 32)
    assert_not SolidQueue::Job.order(:id).last.blocked?, "another agent's ring reads at once"

    reading.unblock_next_blocked_job # as Solid Queue does when the read is done
    assert SolidQueue::ReadyExecution.exists?(job_id: rung.reload.id), "then it reads"
  end

  private
    def ring(concourse_agent = @concourse_agent, token: "a" * 32)
      post concourse_push_path(concourse_agent), headers: { "X-A2A-Notification-Token" => token }
      assert_response :no_content
    end
end
