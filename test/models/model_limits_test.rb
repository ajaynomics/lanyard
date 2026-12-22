require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Which models an agent may run, and how hard it may think on each
# (ModelLimits): the install's, a person's, a workspace's and an agent's own
# `model_limits`, the lowest winning, except that an admin may raise the
# install's for one person.
class ModelLimitsTest < ActiveSupport::TestCase
  include AgentTestHelper

  FABLE = "anthropic/claude-fable-5-2".freeze
  OPUS = "anthropic/claude-opus-5-5".freeze
  GPT = "openai-codex/gpt-6.2-sol".freeze
  GPT_CHATGPT = "openai-chatgpt/gpt-6.1-terra".freeze

  setup do
    @alice = create_user
    @workspace = @alice.personal_workspace
    @agent = @alice.agents.sole
    @saved_cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    # The install's subscriptions are signed in, so only the limits decide.
    models = [ FABLE, OPUS, GPT, GPT_CHATGPT ].index_with { { "id" => it, "thinkingLevels" => Agent::THINKING_LEVELS } }
    Rails.cache.write(ModelCatalog.cache_key, { "models" => models, "signed_in" => %w[ anthropic openai-codex openai-chatgpt ] })
  end

  teardown do
    Rails.cache = @saved_cache
    Current.reset
  end

  test "the install's off blocks a model even where a workspace allows it" do
    @workspace.update!(model_limits: { "fable" => "max" })
    with_limits("fable" => "off") do
      assert_not_includes offered, FABLE
      assert_includes offered, OPUS
      assert_not @agent.update(model: FABLE)
    end
  end

  test "Opus asked to think at max runs at high, and its picker stops at high" do
    with_limits("opus" => "high") do
      @agent.update!(model: OPUS, thinking_level: "max")
      assert_equal "high", @agent.definition([])[:thinkingLevel]
      assert_equal %w[ off minimal low medium high ], ModelCatalog.choices(workspace: @workspace, agent: @agent).find { it.id == OPUS }.thinking_levels
    end
  end

  test "the install's \"gpt\" off hides every GPT model, Codex and ChatGPT alike" do
    with_limits({}) { assert_includes offered, GPT }
    with_limits("gpt" => "off") do
      assert_not_includes offered, GPT
      assert_not_includes offered, GPT_CHATGPT
      assert_includes offered, OPUS
      assert_not @agent.update(model: GPT)
    end
  end

  test "the install's \"gpt\" off is lifted for a workspace with its own OpenAI key, and only that" do
    with_limits("gpt" => "off", "opus" => "high") do
      @workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => "sk-ant-api03-made-up-workspace-key" })
      assert_not_includes offered, GPT

      @workspace.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => "sk-proj-made-up-workspace-key-0000" })
      assert_includes offered, GPT
      assert_includes ModelCatalog.choices(workspace: @workspace).map(&:id), GPT_CHATGPT
      @agent.update!(model: GPT, thinking_level: "max")

      # Its other caps still apply.
      @workspace.update!(model_limits: { "gpt" => "low" })
      assert_equal "low", @agent.reload.definition([])[:thinkingLevel]
      assert_equal "high", ModelLimits.for(@workspace, @agent).top(OPUS)
    end
  end

  test "the install's off is lifted for a Claude model where the workspace has its own Claude plan, and its caps still apply" do
    with_limits("opus" => "off", "fable" => "high") do
      assert_not_includes offered, OPUS

      @workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in", secret: { "key" => "sk-ant-oat01-#{"a" * 40}" })
      assert_includes offered, OPUS
      assert_equal "high", ModelLimits.for(@workspace, @agent).top(FABLE)
    end
  end

  test "a workspace or an agent only narrows the install's cap" do
    with_limits("opus" => "high") do
      @workspace.update!(model_limits: { "opus" => "max" })
      @agent.update!(model: OPUS, thinking_level: "max", model_limits: { "opus" => "xhigh" })
      assert_equal "high", @agent.definition([])[:thinkingLevel]

      @workspace.update!(model_limits: { "opus" => "low" })
      assert_equal "low", @agent.reload.definition([])[:thinkingLevel]
    end
  end

  test "an admin may raise the install's cap for one person; nobody else may set a person's" do
    with_setting(:access, :admins, %w[ sam@example.com ]) do
      Current.email = "alice@example.com"
      assert_not @alice.update(model_limits: { "fable" => "high" })

      Current.email = "sam@example.com"
      @alice.update!(model_limits: { "fable" => "high" })
    end
    with_limits("fable" => "off") do
      assert_includes offered, FABLE
      @agent.update!(model: FABLE, thinking_level: "max")
      assert_equal "high", @agent.definition([])[:thinkingLevel]
    end
  end

  test "a limit names a level or off" do
    assert_not @workspace.update(model_limits: { "opus" => "very high" })
    assert_not @agent.update(model_limits: [ "opus" ])
  end

  test "install_for and own_credential? match main's thinking_credential_for across every model, owner credential, and off-rule" do
    models = YAML.safe_load_file(Rails.root.join("config/pi_durable.yml")).dig("shared", "models") + [ "local/stand-in" ]
    specs = {
      claude_sub: { kind: "claude_sub", name: "Claude sub", secret: { "key" => "sk-ant-oat01-#{"a" * 40}" } },
      anthropic_key: { kind: "anthropic_key", name: "Claude key", secret: { "key" => "sk-ant-api03-made-up-test-key-0000" } },
      gateway: { kind: "gateway", name: "Gateway key", secret: { "key" => "synthetic-gateway-key-1234", "base_url" => "https://gateway.example.test/v1" } },
      openai_key: { kind: "openai_key", name: "OpenAI key", secret: { "key" => "sk-proj-made-up-test-key-000000" } },
      chatgpt_sub: { kind: "chatgpt_sub", name: "ChatGPT sub", secret: { "key" => "made-up-header.made-up-claims.made-up-signature" } }
    }
    combos = [
      [ nil, nil, nil ],
      [ :claude_sub, nil, nil ],
      [ :openai_key, nil, nil ],
      [ :gateway, nil, nil ],
      [ nil, :anthropic_key, nil ],
      [ nil, :chatgpt_sub, nil ],
      [ nil, :gateway, nil ],
      [ nil, nil, :claude_sub ],
      [ nil, nil, :openai_key ],
      [ :claude_sub, :openai_key, nil ],
      [ nil, :anthropic_key, :openai_key ]
    ]
    limit_sets = [
      {},
      { "fable" => "off", "gpt" => "off", "opus" => "high" },
      { "gpt" => "off", "gpt-6" => "low" },
      { "fable" => "bogus" },
      { "claude" => "off", "gateway" => "off", "gemini" => "off", "stand-in" => "off" }
    ]

    combos.each do |agent_kind, workspace_kind, owner_kind|
      [ @agent, @workspace, @alice ].each { it.credentials.destroy_all }
      @agent.credentials.create!(specs.fetch(agent_kind)) if agent_kind
      @workspace.credentials.create!(specs.fetch(workspace_kind)) if workspace_kind
      @alice.credentials.create!(specs.fetch(owner_kind)) if owner_kind

      limit_sets.each do |install_limits|
        with_setting(:pi_durable, :model_limits, install_limits) do
          [ @agent, nil ].each do |paying_agent|
            actual = ModelLimits.for(@workspace, paying_agent)
            paying = paying_agent || Agent.new(workspace: @workspace)

            models.each do |model|
              has_own = Credential.kinds_for(model).any? && paying.thinking_credential_for(model).present?
              effective_install = has_own ? install_limits.select { |_, most| ModelLimits::LEVELS.include?(most) && most != "off" } : install_limits
              expected_top = ModelLimits.new(install: effective_install, person: @workspace.owner&.model_limits,
                workspace: @workspace.model_limits, agent: paying_agent&.model_limits).top(model)

              cell = "combo=#{[ agent_kind, workspace_kind, owner_kind ].inspect} install=#{install_limits.inspect} paying=#{paying_agent ? :agent : :workspace} model=#{model}"
              if expected_top.nil?
                assert_nil actual.top(model), "top mismatch for #{cell}"
              else
                assert_equal expected_top, actual.top(model), "top mismatch for #{cell}"
              end
              assert_equal (expected_top != "off"), actual.offers?(model), "offers? mismatch for #{cell}"
            end
          end
        end
      end
    end
  end

  private
    def with_limits(limits, &)
      with_setting(:pi_durable, :models, [ "local/stand-in", FABLE, OPUS, GPT, GPT_CHATGPT ]) do
        with_setting(:pi_durable, :model_limits, limits, &)
      end
    end

    def offered = ModelCatalog.choices(workspace: @workspace, agent: @agent).map(&:id)
end
