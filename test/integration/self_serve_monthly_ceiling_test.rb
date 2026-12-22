require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

# A self-serve workspace's model spend this UTC month, against
# APP__SELF_SERVE_MONTHLY_COST_CENTS: at or over it, no message reaches its
# agents and the sidecar is refused every step, until the month turns.
class SelfServeMonthlyCeilingTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ConcourseTestHelper

  US = "+12125550123".freeze
  CANADA = "+14165550123".freeze
  UK = "+442071838750".freeze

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
        # The approved words, whole: no "Stopped" in front, on the thread or in a notification.
        words = "Your assistant has used this month’s free early access and is paused until the 1st. Nothing is charged. Questions? support@acn.test"
        with_setting(:app, :support_address, "support@acn.test") do
          assert_equal words, Conversation::Failure.sentence(@conversation.failure, @conversation)
          assert_equal words, Conversation::Failure.status(@conversation.failure, @conversation)
        end
        assert_no_bill_words words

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
    # The approved words: what the peer is told.
    refusal = "Not delivered: this assistant is paused until the 1st of next month (UTC). Send it again then."
    rejected = stub_request(:patch, "#{ORIGIN}/tasks/task-1")
      .with { JSON.parse(it.body, symbolize_names: true) in { state: "TASK_STATE_REJECTED", message: { parts: [ { text: ^refusal } ] } } }
      .to_return(headers: { "Content-Type" => "application/json" }, body: concourse_task(state: "TASK_STATE_REJECTED").to_json)

    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      spend "20"
      concourse.sweep
      concourse.sweep
    end

    assert_not_requested @submissions
    assert_requested rejected, times: 1
    assert_no_bill_words refusal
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

  # Calls cost the install what voip.ms bills: by the dialled number's country, in 6-second steps,
  # under the same ceiling, never a second one. Only this month's.
  test "a US call counts toward the ceiling at $0.010 a minute, in 6-second steps, with model spend, this month only" do
    travel_to Time.utc(2026, 12, 15, 12) do
      with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
        spend "19.98"
        call_for US, ms: 3_600_000, at: Time.utc(2026, 11, 30, 23)
        call_for US, ms: 60_001, at: Time.utc(2026, 12, 2) # 61 s, billed 66: 1.1 cents
        assert_not @workspace.over_monthly_ceiling?, "1,998 cents of models and 1.1 for the call"

        call_for US, ms: 53_001, at: Time.utc(2026, 12, 3) # 54 s: 0.9 cents
        assert @workspace.over_monthly_ceiling?, "2,000 cents"
        assert_not @workspace.over_monthly_ceiling?(at: Time.utc(2026, 12, 2, 12)), "as it stood before the second call"
        assert_refused
      end
    end
  end

  test "a Canadian call counts toward the ceiling at $0.009 a minute, in 6-second steps" do
    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      spend "19.99"
      call_for CANADA, ms: 65_001 # 66 s: 0.99 cents
      assert_not @workspace.over_monthly_ceiling?, "1,999.99 cents"

      call_for CANADA, ms: 1 # a step, 6 s: 0.09 cents
      assert @workspace.over_monthly_ceiling?, "2,000.08 cents"
    end
  end

  # A call made while the workspace was ordinary, to a country with no rate, is never free.
  test "a call to a country with no rate is reported and counted at the highest rate" do
    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      spend "19.99"
      call_for UK, ms: 59_999 # 60 s at the highest rate, $0.010: 1 cent
      assert_error_reported(Tool::PlaceCall::NoRate) do
        assert @workspace.over_monthly_ceiling?, "1,999 cents of models and 1 for the call"
      end
    end
  end

  # A call whose transcript never came counts its whole grant against the minutes, so its cost
  # counts the same seconds, not nothing.
  test "a call whose transcript never came costs its whole grant" do
    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      spend "19.90"
      call_for US, ms: nil, max_seconds: 594 # 9.9 cents
      assert_not @workspace.over_monthly_ceiling?, "1,999.9 cents"

      call_for US, ms: nil, max_seconds: 6 # 0.1 cents
      assert @workspace.over_monthly_ceiling?, "2,000 cents"

      call_for US, ms: nil, max_seconds: 0 # dialled nothing: free
      call_for US, ms: nil # an ordinary call with no grant and no transcript: nothing to count
      assert_equal BigDecimal("10"), @workspace.outbound_calls.cost_cents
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
    # A call the workspace's agent made to `number`, whose transcript's last line starts `ms` in (none when nil),
    # granted `max_seconds`, as at `at`.
    def call_for(number, ms:, at: Time.current, max_seconds: nil)
      invocation = @conversation.invocations.create!(task_id: "7", call_id: "call-#{SecureRandom.hex(4)}", tool_name: "place_call",
        arguments: { "number" => number, "purpose" => "Ask." }, digest: "digest", state: "succeeded")
      transcript = [ { "speaker" => "agent", "at" => 0, "words" => "Hello." }, { "speaker" => "other", "at" => ms, "words" => "Bye." } ] if ms
      OutboundCall.create!(invocation:, purpose: "Ask.", created_at: at, ended_at: at, transcript:, max_seconds:)
    end

    def spend(dollars, at: Time.current)
      @workspace.model_usages.create!(agent: @agent, agent_name: @agent.name, model: "anthropic/claude-sonnet-5-5",
        total_tokens: 1, cost: BigDecimal(dollars), created_at: at)
    end

    def assert_allowed
      post "/agent/accesses", params: { actorId: @owner.id.to_s, workspaceId: @agent.id.to_s }, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal true, response.parsed_body["allowed"]
    end

    # The ceiling's words can't read like a bill.
    def assert_no_bill_words(words)
      [ "$", "spending", "AI" ].each { assert_not_includes words, it }
    end

    def assert_refused
      post "/agent/accesses", params: { actorId: @owner.id.to_s, workspaceId: @agent.id.to_s }, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal({ "allowed" => false }, response.parsed_body)
    end
end
