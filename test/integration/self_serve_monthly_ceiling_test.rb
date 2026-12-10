require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

# A self-serve workspace's model spend this UTC month, against
# APP__SELF_SERVE_MONTHLY_COST_CENTS: at or over it, no message reaches its
# agents and the sidecar is refused every step, until the month turns.
class SelfServeMonthlyCeilingTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ConcourseTestHelper

  setup do
    install_sidecar_settings
    @owner = create_user(name: "Owner", email: "operator@example.com")
    @agent = @owner.agents.sole
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true)
    @conversation = create_conversation(@agent)
    @submissions = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
      .to_return(status: 202, body: { id: 31, status: "placed" }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "just under the ceiling runs; at it and over it, steps are refused and a message is not sent, saying why" do
    travel_to Time.utc(2026, 12, 15, 12) do
      with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
        spend "19.999999", at: Time.utc(2026, 12, 1)
        assert_not @workspace.over_monthly_ceiling?
        assert_allowed
        @conversation.submit("Under", request_id: "under")
        assert_requested @submissions, times: 1

        spend "0.000001"
        assert @workspace.over_monthly_ceiling?, "at the ceiling"
        assert_refused
        assert_nil @conversation.submit("At", request_id: "at")
        assert_requested @submissions, times: 1
        assert_equal Conversation::Failure::MONTHLY_LIMIT, @conversation.reload.failure
        assert_equal "Stopped: this workspace has reached its monthly spending limit. Its agents can work again from the 1st of next month (UTC).",
          Conversation::Failure.sentence(@conversation.failure)

        spend "5"
        assert_refused
        assert_nil @conversation.submit("Over", request_id: "over")
        assert_requested @submissions, times: 1
      end
    end
  end

  test "a run the ceiling stopped mid-turn says why, not the step the sidecar was refused" do
    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      @conversation.receive_frame(seq: 1, busy: false, tail: "", failure: "model_error")
      assert_equal "model_error", @conversation.reload.failure, "under the ceiling, the sidecar's reason stands"

      spend "20"
      @conversation.receive_frame(seq: 2, busy: false, tail: "", failure: "model_error")
      assert_equal Conversation::Failure::MONTHLY_LIMIT, @conversation.reload.failure
    end
  end

  test "a Concourse sender over the ceiling is told why, and its task ends" do
    concourse = create_concourse_agent(@agent)
    stub_concourse_session
    stub_concourse(:get, "agents/7/tasks?pageSize=50", { tasks: [ concourse_task(messages: [ [ "m-1", "Book Friday?" ] ]) ], blockedTasks: [], nextPageToken: "" })
    rejected = stub_request(:patch, "#{ORIGIN}/tasks/task-1")
      .with { JSON.parse(it.body, symbolize_names: true) in { state: "TASK_STATE_REJECTED", message: { parts: [ { text: Conversation::Failure::MONTHLY_LIMIT_REFUSAL } ] } } }
      .to_return(headers: { "Content-Type" => "application/json" }, body: concourse_task(state: "TASK_STATE_REJECTED").to_json)

    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      spend "20"
      concourse.sweep
      concourse.sweep
    end

    assert_not_requested @submissions
    assert_requested rejected, times: 1
  end

  test "a new UTC month starts the count again" do
    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      travel_to Time.utc(2026, 12, 31, 23, 59) do
        spend "25"
        assert_refused
      end
      travel_to Time.utc(2027, 1, 1, 0, 0) do
        assert_not @workspace.over_monthly_ceiling?
        assert_allowed
        @conversation.submit("Happy new year", request_id: "january")
        assert_requested @submissions, times: 1
      end
    end
  end

  test "an ordinary workspace, or a blank setting, has no ceiling" do
    spend "25"
    assert_nil DurableAssistants.config(:app, :self_serve_monthly_cost_cents)
    assert_allowed

    @workspace.update!(self_serve: false)
    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      assert_not @workspace.over_monthly_ceiling?
      assert_allowed
      @conversation.submit("Ordinary", request_id: "ordinary")
      assert_requested @submissions, times: 1
    end
  end

  test "with the agent limit and the ceiling both set, each refuses on its own and says its own reason" do
    sign_in_via_ajent(subject: "sub-owner", email: "operator@example.com", name: "Owner")
    agent_limit = I18n.t("agents.limit.heading")

    # The test install's operator is an admin, who has no agent limit.
    with_setting(:access, :admins, []) do
      with_setting(:app, :self_serve_agent_limit, 2) do
        with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
          assert_difference -> { @workspace.agents.count } do
            post agents_path, params: { agent: { name: "Second helper" } }
          end

          # At the agent limit, under the ceiling: no new agent, but messages still go.
          assert_no_difference -> { Agent.count } do # tenancy-ok: counts every agent, to show none was made anywhere
            post agents_path, params: { agent: { name: "Third helper" } }
          end
          assert_select "h1", agent_limit
          assert_allowed
          @conversation.submit("Still here", request_id: "limit-only")
          assert_requested @submissions, times: 1
          assert_nil @conversation.reload.failure

          # Over the ceiling too: a message is refused for the ceiling, and a new
          # agent still for the agent limit.
          spend "20"
          assert_refused
          assert_nil @conversation.submit("Over", request_id: "both")
          assert_requested @submissions, times: 1
          assert_equal Conversation::Failure::MONTHLY_LIMIT, @conversation.reload.failure
          post agents_path, params: { agent: { name: "Third helper" } }
          assert_select "h1", agent_limit

          # Under the agent limit, still over the ceiling: an agent can be made,
          # and messages stay refused.
          @workspace.agents.find_by!(name: "Second helper").destroy!
          assert_difference -> { @workspace.agents.count } do
            post agents_path, params: { agent: { name: "Room again" } }
          end
          assert_refused
          assert_nil @conversation.submit("Still over", request_id: "ceiling-only")
          assert_requested @submissions, times: 1
        end
      end
    end
  end

  private
    def spend(dollars, at: Time.current)
      @workspace.model_usages.create!(agent: @agent, agent_name: @agent.name, model: "anthropic/claude-sonnet-5-5",
        total_tokens: 1, cost: BigDecimal(dollars), created_at: at)
    end

    def assert_allowed
      post "/agent/accesses", params: { actorId: @owner.id.to_s, workspaceId: @agent.id.to_s }, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal true, response.parsed_body["allowed"]
    end

    def assert_refused
      post "/agent/accesses", params: { actorId: @owner.id.to_s, workspaceId: @agent.id.to_s }, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal({ "allowed" => false }, response.parsed_body)
    end
end
