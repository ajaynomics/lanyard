require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# People on the plan an admin lends them get Haiku at most, and own plans for
# every model and setting. A self-serve agent
# thinking on the install's lent sign-in, with no plan of its owner's
# (Agent#basic_plan?), runs Haiku (Agent::BASIC_MODEL) at the starter's
# thinking, whatever its own model or the install's default; and /model and
# /thinking answer that its settings are fixed. With her own Claude plan,
# everything is hers again. Nothing stored changes.
class BasicPlanTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  HAIKU = "anthropic/claude-haiku-5-5".freeze
  OPUS = "anthropic/claude-opus-5-5".freeze
  SONNET = "anthropic/claude-sonnet-5-5".freeze
  LIMITS = { "opus" => "off", "sonnet" => "off", "fable" => "off" }.freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true, install_sign_in: true)
  end
  teardown { remove_sidecar_settings }

  test "a lent-plan agent set to Opus before the limits runs Haiku at the starter's thinking, and its own plan runs Opus again" do
    @agent.update_columns(model: OPUS, thinking_level: "low")

    on_the_basic_plan do
      assert @agent.basic_plan?
      assert_equal [ HAIKU, Agent.starter(:assistant)[:thinking_level] ], ran(@agent)
      assert_equal OPUS, @agent.reload.model, "nothing stored changes"

      @workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in", secret: { "key" => "sk-ant-oat01-#{"a" * 40}" })
      assert_not @agent.reload.basic_plan?
      assert_equal [ OPUS, "low" ], ran(@agent)
    end
  end

  test "a lent-plan agent on Haiku keeps Haiku, at the starter's thinking" do
    @agent.update_columns(model: HAIKU, thinking_level: "off")

    on_the_basic_plan { assert_equal [ HAIKU, Agent.starter(:assistant)[:thinking_level] ], ran(@agent) }
  end

  test "a lent-plan agent on a model the install leaves on still runs Haiku" do
    @agent.update_columns(model: SONNET)

    on_the_basic_plan(LIMITS.except("sonnet")) { assert_equal HAIKU, ran(@agent).first }
  end

  test "a lent-plan agent set to Sonnet, on an install whose default is Sonnet, runs Haiku" do
    @agent.update_columns(model: SONNET)

    on_the_basic_plan({}) do
      with_setting(:app, :default_model, SONNET) { assert_equal HAIKU, ran(@agent).first }
    end
  end

  test "where the install's limits turn Haiku off, the basic plan still runs Haiku, thinking off" do
    @agent.update_columns(model: SONNET)

    on_the_basic_plan(LIMITS.merge("haiku" => "off")) { assert_equal [ HAIKU, "off" ], ran(@agent) }
  end

  test "a lend to the workspace alone, not the agent, is the basic plan, and runs Haiku" do
    @agent.update_columns(model: OPUS, install_sign_in: false)

    on_the_basic_plan do
      assert @workspace.reload.install_sign_in?
      assert @agent.reload.basic_plan?
      assert_equal HAIKU, ran(@agent).first
    end
  end

  test "a lend to the agent alone, not its workspace, is the basic plan too" do
    @workspace.update!(install_sign_in: false)
    @agent.update_columns(model: OPUS, install_sign_in: true)

    on_the_basic_plan do
      assert @agent.reload.basic_plan?
      assert_equal HAIKU, ran(@agent).first
    end
  end

  test "an ordinary workspace's agent runs its own model, limits or not" do
    @workspace.update!(self_serve: false)
    @agent.update_columns(model: OPUS, thinking_level: "low")

    on_the_basic_plan { assert_equal OPUS, ran(@agent).first }
  end

  test "/model and /thinking on the basic plan say its settings are fixed and where to connect her plan, and change nothing" do
    @agent.update_columns(model: HAIKU, thinking_level: "medium")
    back = { "Referer" => agent_url(@agent) }
    fixed = "I can’t change that while I’m on Example’s basic plan. Connect your own Claude plan and I can: " \
      "#{DurableAssistants.config(:app, :url)}#{workspace_credentials_path(@workspace)}"

    on_the_basic_plan do
      patch agent_path(@agent), params: { command: "model", agent: { model: "opus" } }, headers: back
      assert_redirected_to agent_url(@agent)
      assert_equal fixed, flash[:alert]

      patch agent_path(@agent), params: { command: "model", agent: { model: "haiku" } }, headers: back
      assert_equal fixed, flash[:alert]

      patch agent_path(@agent), params: { command: "thinking", agent: { thinking_level: "high" } }, headers: back
      assert_equal fixed, flash[:alert]
    end
    assert_equal [ HAIKU, "medium" ], [ @agent.reload.model, @agent.thinking_level ]
  end

  test "with her own Claude plan, /model changes the model as before" do
    @workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in", secret: { "key" => "sk-ant-oat01-#{"a" * 40}" })
    @agent.update_columns(model: HAIKU)

    on_the_basic_plan do
      patch agent_path(@agent), params: { command: "model", agent: { model: OPUS } }, headers: { "Referer" => agent_url(@agent) }
    end
    assert_equal OPUS, @agent.reload.model
  end

  test "the basic plan's agent is told what to answer when asked to change its model or settings" do
    on_the_basic_plan do
      assert_includes @agent.definition([])[:instructions],
        "I can't change that while I'm on Example's basic plan. Connect your own Claude plan and I can: " \
        "#{DurableAssistants.config(:app, :url)}#{workspace_credentials_path(@workspace)}"
      @workspace.update!(install_sign_in: false)
      @agent.update!(install_sign_in: false)
      assert_not_includes @agent.reload.definition([])[:instructions], "basic plan"
    end
  end

  private
    def on_the_basic_plan(limits = LIMITS, &)
      with_setting(:pi_durable, :models, [ "local/stand-in", HAIKU, SONNET, OPUS ]) do
        with_setting(:app, :default_model, nil) do
          with_setting(:app, :name, "Example") { with_setting(:pi_durable, :model_limits, limits, &) }
        end
      end
    end

    def ran(agent) = agent.definition([]).values_at(:model, :thinkingLevel)
end
