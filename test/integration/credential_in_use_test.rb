require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The Models page marks each saved plan or key its assistants run on, in
# The approved words for its kind (Credential::IN_USE), read from the credential
# a model runs on (Agent#thinking_credential_for). An office's page says under
# the list that an assistant's own, on its page, comes first. Every key is made up.
class CredentialInUseTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  OPUS = "anthropic/claude-opus-5-5".freeze
  FABLE = "anthropic/claude-fable-5-2".freeze
  GPT = "openai-codex/gpt-6.1-sol".freeze
  CLAUDE_SIGN_IN = "sk-ant-oat01-made-up-for-tests-only-wxyz".freeze
  CLAUDE_KEY = "sk-ant-api03-made-up-for-tests-only-wxyz".freeze
  OPENAI_KEY = "sk-proj-made-up-for-tests-only-0123".freeze
  GATEWAY = { "key" => "gw-made-up-key-4321", "base_url" => "https://gateway.example.test" }.freeze
  HELP = "An assistant with its own plan or key on its page uses that one instead, for the same kind of model.".freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    @owner = User.find_by!(oidc_sub: "owner") # tenancy-ok: the person this test signed in
    @workspace = Workspace.make(name: "Pilot", owner: @owner)
  end
  teardown { remove_sidecar_settings }

  test "each kind's row says what it is in use for, in the approved words" do
    assert_equal({ "claude_sub" => "In use for Claude models", "anthropic_key" => "In use for Claude models",
                   "gateway" => "In use for the Claude models it serves", "openai_key" => "In use for GPT models" }, Credential::IN_USE)
    assert_equal({ "claude_sub" => "In use for Claude models the gateway doesn’t serve",
                   "anthropic_key" => "In use for Claude models the gateway doesn’t serve" }, Credential::IN_USE_BESIDE_GATEWAY)
  end

  test "an office's Models page marks the plan its assistants run on, and the one saved last where both run a model" do
    offering([ OPUS, GPT ]) do
      @workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in", secret: { "key" => CLAUDE_SIGN_IN })
      @workspace.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => OPENAI_KEY })
      get workspace_credentials_path(@workspace)
      assert_equal [ "Claude sign-in In use for Claude models", "OpenAI API key In use for GPT models" ], marked
      assert_select "#credentials_help", text: HELP

      @workspace.credentials.create!(kind: "gateway", name: "Gateway", secret: GATEWAY)
      get workspace_credentials_path(@workspace)
      assert_equal [ "Gateway In use for the Claude models it serves", "OpenAI API key In use for GPT models" ], marked,
        "the gateway, saved last, runs every Claude model offered; the Claude plan runs none"
    end
  end

  # The approved words for the edge: a gateway saved after a Claude plan or key runs the Claude models it
  # serves (Credential.thinking, newest first), so the older one runs only the rest, here Fable.
  test "a Claude plan runs the Claude models a gateway saved after it doesn't serve, and says so" do
    offering([ OPUS, FABLE ]) do
      @workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in", secret: { "key" => CLAUDE_SIGN_IN })
      @workspace.credentials.create!(kind: "gateway", name: "Gateway", secret: GATEWAY)
      get workspace_credentials_path(@workspace)
      assert_equal [ "Claude sign-in In use for Claude models the gateway doesn’t serve", "Gateway In use for the Claude models it serves" ], marked
    end
  end

  test "an assistant's own Claude API key runs the Claude models its own newer gateway doesn't serve, and says so" do
    agent = @owner.start_agent("Pilot helper", workspace: @workspace)
    offering([ OPUS, FABLE ]) do
      agent.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
      agent.credentials.create!(kind: "gateway", name: "Gateway", secret: GATEWAY)
      get agent_credentials_path(agent)
      assert_equal [ "Claude API key In use for Claude models the gateway doesn’t serve", "Gateway In use for the Claude models it serves" ], marked
    end
  end

  test "a newer Claude plan runs every Claude model, so a workspace's older gateway is unmarked and the plan says plain Claude models" do
    offering([ OPUS, FABLE ]) do
      @workspace.credentials.create!(kind: "gateway", name: "Gateway", secret: GATEWAY)
      @workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in", secret: { "key" => CLAUDE_SIGN_IN })
      get workspace_credentials_path(@workspace)
      assert_equal [ "Claude sign-in In use for Claude models" ], marked
    end
  end

  test "an assistant's own Claude plan runs every Claude model before its workspace's gateway, and says plain Claude models" do
    agent = @owner.start_agent("Pilot helper", workspace: @workspace)
    offering([ OPUS, FABLE ]) do
      @workspace.credentials.create!(kind: "gateway", name: "Gateway", secret: GATEWAY)
      agent.credentials.create!(kind: "claude_sub", name: "Claude sign-in", secret: { "key" => CLAUDE_SIGN_IN })
      get agent_credentials_path(agent)
      assert_equal [ "Claude sign-in In use for Claude models" ], marked
    end
  end

  test "a key no offered model runs on is not marked" do
    offering([ OPUS ]) do
      @workspace.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => OPENAI_KEY })
      get workspace_credentials_path(@workspace)
      assert_select "#credentials .ui-row", count: 1
      assert_empty marked
    end
  end

  test "one assistant's page marks its own, and has no line about assistants' own" do
    agent = @owner.start_agent("Pilot helper", workspace: @workspace)
    offering([ OPUS ]) do
      @workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in", secret: { "key" => CLAUDE_SIGN_IN })
      agent.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
      get agent_credentials_path(agent)
      assert_equal [ "Claude API key In use for Claude models" ], marked
      assert_select "#credentials_help", count: 0
    end
  end

  test "a self-serve owner's Models page marks hers, and has no line about assistants' own, which have no page there" do
    @workspace.update!(self_serve: true)
    offering([ OPUS ]) do
      @workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
      get workspace_credentials_path(@workspace)
      assert_equal [ "Claude API key In use for Claude models" ], marked
      assert_select "#credentials_help", count: 0
    end
  end

  private
    def offering(models, &)
      with_setting(:pi_durable, :models, models) { with_setting(:pi_durable, :model_limits, {}, &) }
    end

    # Each marked row, as "label marker".
    def marked
      css_select("#credentials .ui-row").filter_map do |row|
        marker = row.at_css(".credential__in-use")
        "#{row.at_css(".ui-row__label").children.first.text.squish} #{marker.text.squish}" if marker
      end
    end
end
