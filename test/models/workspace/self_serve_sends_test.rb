require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/email_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

class Workspace::SelfServeSendsTest < ActiveSupport::TestCase
  include AgentTestHelper
  include EmailTestHelper
  include VoipmsTestHelper
  include ActiveJob::TestHelper
  include ActionMailer::TestHelper

  setup do
    install_email_settings
    install_voipms_settings
    ActionMailer::Base.deliveries.clear
    @owner = create_user
    @workspace = @owner.personal_workspace
    @workspace.update!(self_serve: true)
    @owner.update!(username: "alice")
    @agent = @workspace.agents.sole
    @other_agent = @owner.start_agent("The other agent")
    @other_agent.update_column(:phone_number, "6475550123") # as the install's pool gives one; by hand is refused here
    @texts = stub_voipms
  end

  teardown do
    remove_email_settings
    remove_voipms_settings
  end

  test "text and email share a daily allowance across agents, and known numbers still reach the carrier at the cap" do
    travel_to Time.utc(2026, 12, 7, 18)
    texted_before(@other_agent, "4165550199")
    with_setting(:app, :self_serve_daily_new_recipients, 1) do
      assert_equal "done", text("first", "4165550199")[:status]
      assert_limited email("blocked", "alice@example.com")
      assert_empty ActionMailer::Base.deliveries
      assert_equal "done", text("known", "4165550199")[:status]
      assert_equal %w[ 4165550199 4165550199 ], @texts.pluck("dst")
    end
  end

  test "new To, Cc and Bcc addresses count together; a refused mail consumes no slots" do
    travel_to Time.utc(2026, 12, 2, 23, 59) do
      with_setting(:app, :self_serve_daily_new_recipients, 2) do
        assert_limited email("too-many", "first@example.com", cc: [ "second@example.com" ], bcc: [ "third@example.com" ])
        assert_empty ActionMailer::Base.deliveries
        assert_equal "done", email("second", "second@example.com", cc: [ "SECOND@example.com" ], bcc: [ "third@example.com" ])[:status]
        assert_limited email("not-yet", "first@example.com")
        assert_equal "done", email("known", "Third@example.com")[:status]
        assert_equal 2, ActionMailer::Base.deliveries.size
      end
    end
    travel_to Time.utc(2026, 12, 3) do
      with_setting(:app, :self_serve_daily_new_recipients, 1) do
        assert_equal "done", email("known-tomorrow", "SECOND@example.com")[:status]
        assert_equal "done", email("new-tomorrow", "first@example.com")[:status]
        assert_limited email("too-many-tomorrow", "fourth@example.com")
      end
    end
  end

  test "leaving the limit blank allows new recipients, and a later limit remembers them" do
    travel_to Time.utc(2026, 12, 7, 18)
    assert_nil DurableAssistants.config(:app, :self_serve_daily_new_recipients)
    assert_equal "done", email("unset-first", "first@example.com")[:status]
    assert_equal "done", email("unset-second", "second@example.com")[:status]
    assert_equal 2, ActionMailer::Base.deliveries.size

    travel 1.day do
      with_setting(:app, :self_serve_daily_new_recipients, 0) do
        assert_equal "done", email("prior", "FIRST@example.com")[:status]
        assert_limited email("new", "third@example.com")
      end
    end
  end

  test "an ordinary workspace is unaffected even with a zero allowance" do
    travel_to Time.utc(2026, 12, 7, 18)
    ordinary = create_user(name: "Tomas").agents.sole
    ordinary.workspace.update!(approval_policy: "everything")
    with_setting(:app, :self_serve_daily_new_recipients, 0) do
      assert_limited email("denied", "tomas@example.com")
      assert_equal "done", email("ordinary", "tomas@example.com", agent: ordinary)[:status]
      assert_equal [ "tomas@example.com" ], ActionMailer::Base.deliveries.sole.to
    end
  end

  private
    def assert_limited(outcome)
      assert outcome[:isError], outcome.inspect
      assert_match(/daily limit for new recipients/, outcome.dig(:result, :error))
    end

    def email(id, recipient, agent: @agent, cc: [], bcc: [])
      run_send(agent, "send_email", id, { "to" => [ recipient ], "cc" => cc, "bcc" => bcc, "subject" => id, "body" => "Hello" })
    end

    def text(id, number)
      run_send(@other_agent, "send_text", id, { "to" => number, "body" => id })
    end

    # Nothing asks a card, as on an install that approves everything (a
    # self-serve workspace may not choose that itself), so only the allowance stops a send.
    def run_send(agent, tool, id, arguments)
      conversation = agent.reload.conversation
      payload = invocation_payload(conversation, tool:, arguments:, call_id: id)
      send_call = -> { Invocation.receive(conversation, task_id: payload[:taskId], call_id: id, tool:, arguments:, digest: payload[:digest]) }
      with_setting(:app, :approvals, "everything") do
        send_call.call
        perform_enqueued_jobs(only: InvocationCallJob)
        send_call.call.deep_symbolize_keys
      end
    end
end
