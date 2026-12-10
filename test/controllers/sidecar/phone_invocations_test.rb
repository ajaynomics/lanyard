require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/caldav_test_helper"

class Sidecar::PhoneInvocationsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, CaldavTestHelper, ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    @agent = create_user.agents.sole
    @conversation = create_conversation(@agent)
  end
  teardown { remove_sidecar_settings }

  test "a legacy phone invocation cannot be replayed as chat work" do
    call = invocation_payload(@conversation, tool: "current_time", arguments: {})
    old = call.except(:digest).merge(phone: true)
    old[:digest] = Agent::Canonical.digest(old)

    assert_no_difference "Invocation.count" do
      post_call old
      assert_response :conflict
      post_call old.except(:phone)
      assert_response :conflict
    end

    post_call call
    assert_response :success
    assert response.parsed_body.fetch("result").fetch("now").present?
    assert_equal 1, @conversation.invocations.count
  end

  test "the shared invocation path can read past calendar dates without a special phone wait" do
    install_caldav
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password", time_zone: "UTC")
    call = invocation_payload(@conversation, tool: "calendar_find", arguments: { "kind" => "events", "from" => "2026-02-03", "to" => "2026-02-04" })
    assert_enqueued_jobs 1, only: InvocationCallJob do
      post_call call
      assert_response :success
      assert_equal "waiting", response.parsed_body.fetch("status")
    end
    perform_enqueued_jobs(only: InvocationCallJob)
    post_call call
    assert_response :success
    assert_equal "done", response.parsed_body.fetch("status")
    refute response.parsed_body.fetch("isError")
  ensure
    remove_caldav
  end

  private
    def post_call(data)
      post "/agent/invocations", params: data, headers: rails_bearer, as: :json
    end
end
