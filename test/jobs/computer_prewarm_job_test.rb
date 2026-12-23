require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A new agent's boxd machine starts as soon as the agent exists, so its first
# message need not wait minutes for a first boot. The sidecar keeps one start
# per machine (agent/test/computer-wake.test.mjs): a first message sent while
# it starts waits on it, and one sent after a failed start tries again on the
# same machine, since the thread, and so the machine's name, is the same.
class ComputerPrewarmJobTest < ActiveJob::TestCase
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "a new person's starter agent with a boxd computer starts it as soon as it exists; one with a Sprite waits for its first message" do
    with_boxd_starter do
      assert_enqueued_with(job: ComputerPrewarmJob) { create_user(name: "Marco") }
    end
    with_setting(:app, :starter_computer, "sprites") do
      assert_no_enqueued_jobs(only: ComputerPrewarmJob) { create_user(name: "Robin") }
    end
  end

  test "admits the agent's thread, then asks the sidecar to start its machine as its definition names it" do
    with_boxd_starter do
      agent = create_user.agents.sole
      admitted = stub_request(:post, "#{SIDECAR}/v1/conversations").to_return(status: 201, body: { id: 17 }.to_json)
      woken = stub_request(:post, "#{SIDECAR}/v1/conversations/17/computer/wake")
        .with(body: { computer: agent.computer.descriptor, actorId: agent.user_id.to_s, workspaceId: agent.id.to_s },
              headers: { "Authorization" => "Bearer #{SIDECAR_TOKEN}" })
        .to_return(status: 202, body: { waking: true }.to_json)

      ComputerPrewarmJob.perform_now(agent)

      assert_requested admitted
      assert_requested woken
      assert_equal "17", agent.conversation.reload.durable_id
    end
  end

  # Tried once: the first message starts the machine as it always has, in the same thread.
  test "a start the sidecar refuses is logged and dropped, and the first message carries on in the thread it admitted" do
    with_boxd_starter do
      agent = create_user.agents.sole
      clear_enqueued_jobs
      admitted = stub_request(:post, "#{SIDECAR}/v1/conversations").to_return(status: 201, body: { id: 17 }.to_json)
      stub_request(:post, "#{SIDECAR}/v1/conversations/17/computer/wake").to_return(status: 503, body: { error: "computer_unavailable" }.to_json)

      logged = log { assert_nothing_raised { ComputerPrewarmJob.perform_now(agent) } }

      assert_match(/Computer prewarm for agent #{agent.id} failed \(.*503 computer_unavailable\); its first message starts the computer/, logged)
      assert_no_enqueued_jobs only: ComputerPrewarmJob
      agent.conversation.reload.admit!
      assert_requested admitted, times: 1
    end
  end

  test "a sidecar that cannot be reached is logged and dropped, and the first message admits the thread as before" do
    with_boxd_starter do
      agent = create_user.agents.sole
      clear_enqueued_jobs
      stub_request(:post, "#{SIDECAR}/v1/conversations").to_raise(Errno::ECONNREFUSED)

      logged = log { assert_nothing_raised { ComputerPrewarmJob.perform_now(agent) } }

      assert_match(/Computer prewarm for agent #{agent.id} failed/, logged)
      assert_no_enqueued_jobs only: ComputerPrewarmJob
      assert_nil agent.conversation.reload.durable_id
      assert_not_requested :post, %r{/computer/wake}
    end
  end

  test "only the first conversation of a new account with a confirmed email prewarms, never a second computer" do
    with_boxd_starter do
      user = create_user(name: "Marco")
      starter = user.agents.sole
      clear_enqueued_jobs

      # A second conversation on the starter never prewarms.
      starter.conversations.create!(parent: starter.conversation, root: starter.conversation, request_id: "branch-1", title: "Branch")
      ComputerPrewarmJob.perform_now(starter)

      # A second agent on the same account never enqueues or starts a second computer.
      second = nil
      assert_no_enqueued_jobs(only: ComputerPrewarmJob) { second = user.start_agent("Second") }
      ComputerPrewarmJob.perform_now(second)

      # An account without a confirmed email never prewarms.
      unconfirmed = User.create!(oidc_sub: "sub-no-email", email: "")
      agent = nil
      assert_no_enqueued_jobs(only: ComputerPrewarmJob) { agent = unconfirmed.start_agent("Pending") }
      ComputerPrewarmJob.perform_now(agent)
    end

    assert_not_requested :post, %r{/v1/conversations}
  end

  test "a computer that is held, off, or not a boxd machine is left for its first message" do
    with_boxd_starter do
      agent = create_user.agents.sole
      agent.computer.hold!
      ComputerPrewarmJob.perform_now(agent)
      agent.computer.update!(held_at: nil, state: "off")
      ComputerPrewarmJob.perform_now(agent)
      agent.computer.update!(provider: "sprites", state: "on")
      ComputerPrewarmJob.perform_now(agent)
    end

    assert_not_requested :post, %r{/v1/conversations}
  end

  private
    def with_boxd_starter(&)
      with_setting(:pi_durable, :computers, %w[ local sprites ssh boxd ]) do
        with_setting(:pi_durable, :self_serve_boxd, true) do
          with_setting(:app, :starter_computer, "boxd", &)
        end
      end
    end

    def log
      output = StringIO.new
      capture = ActiveSupport::Logger.new(output, level: :info)
      Rails.logger.broadcast_to(capture)
      yield
      output.string
    ensure
      Rails.logger.stop_broadcasting_to(capture)
    end
end
