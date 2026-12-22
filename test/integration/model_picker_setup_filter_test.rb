require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The model picker shows only models the workspace has a setup for (a
# subscription, an API key, or a gateway). With no setup, the settings page
# shows an empty state with a "Connect a subscription, API key or gateway" link
# instead of a model dropdown.
class ModelPickerSetupFilterTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  OPUS = { id: "anthropic/claude-opus-5-5", name: "Claude Opus 5.5", thinkingLevels: %w[ off low medium high ] }.freeze
  SONNET = { id: "anthropic/claude-sonnet-5-5", name: "Claude Sonnet 5.5", thinkingLevels: %w[ off low medium high ] }.freeze
  HAIKU = { id: "anthropic/claude-haiku-5-5", name: "Claude Haiku 5.5", thinkingLevels: %w[ off low medium ] }.freeze
  OPUS_API = { id: "anthropic-api/claude-opus-5-5", name: "Claude Opus 5.5", thinkingLevels: %w[ off low medium high ] }.freeze
  SONNET_API = { id: "anthropic-api/claude-sonnet-5-5", name: "Claude Sonnet 5.5", thinkingLevels: %w[ off low medium high ] }.freeze
  SOL_SUB = { id: "openai-codex/gpt-6.1-sol", name: "GPT-6.1 Sol", thinkingLevels: %w[ low medium high ] }.freeze
  SOL_API = { id: "openai/gpt-6.1-sol", name: "GPT-6.1 Sol", thinkingLevels: %w[ low medium high ] }.freeze
  NEON = { id: "google-ai-ultra/gemini-4-neon", name: "Gemini 4 Neon", thinkingLevels: %w[ low medium high ] }.freeze
  GW_OPUS = { id: "gateway/bedrock/claude-opus-5-5", name: "Claude Opus 5.5", thinkingLevels: %w[ off low medium high ] }.freeze
  GW_SONNET = { id: "gateway/bedrock/claude-sonnet-5-5", name: "Claude Sonnet 5.5", thinkingLevels: %w[ off low medium high ] }.freeze

  ALL_MODELS = [ OPUS, SONNET, HAIKU, OPUS_API, SONNET_API, SOL_SUB, SOL_API, NEON, GW_OPUS, GW_SONNET ].freeze
  ALL_IDS = ALL_MODELS.pluck(:id).freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent(subject: "owner-1", email: "owner@example.test", name: "Owner")
    @owner = User.find_by!(oidc_sub: "owner-1") # tenancy-ok: the test reads the person it signed in
    @workspace = @owner.personal_workspace
    @agent = @owner.agents.sole
  end

  teardown { remove_sidecar_settings }

  test "with no setup, ModelCatalog returns no choices and settings shows the empty state link while preserving the agent's model" do
    stub_catalogue(signed_in: [])
    with_setting(:pi_durable, :models, ALL_IDS) do
      @agent.update!(model: SONNET[:id])

      assert_empty ModelCatalog.choices(workspace: @workspace, agent: @agent)

      get agent_path(@agent)
      assert_response :success
      assert_select "select[name='agent[model]']", 0
      assert_select "select[name='agent[thinking_level]']", 0
      assert_select "#agent_model_empty a[href=?]", workspace_credentials_path(@workspace),
        text: "Connect a subscription, API key or gateway"

      # Saving another field while in the empty state does not clear the agent's stored model.
      patch agent_path(@agent), params: { agent: { title: "Operations" } }
      assert_equal [ SONNET[:id], "Operations" ], @agent.reload.slice(:model, :title).values

      # An admin links to the install's Models console (/subscriptions).
      with_setting(:access, :admins, [ @owner.email ]) do
        get agent_path(@agent)
        assert_response :success
        assert_select "#agent_model_empty a[href=?]", subscriptions_path,
          text: "Connect a subscription, API key or gateway"
      end

      # A non-owner member of a shared workspace does not get a 404 link to another owner's credentials page.
      shared = Workspace.make(name: "Shared", owner: @owner)
      shared_agent = @owner.start_agent("Team bot", workspace: shared)
      member = create_user(name: "Member", email: "member@example.test")
      shared.memberships.create!(user: member, role: "member")
      sign_in_via_ajent(subject: member.oidc_sub, email: member.email, name: member.name)

      get agent_path(shared_agent)
      assert_response :success
      assert_select "select[name='agent[model]']", 0
      assert_select "#agent_model_empty a", 0
      assert_select "#agent_model_empty", /No model set up/
    end
  end

  test "with subscription only, picker shows only models backed by that subscription" do
    with_setting(:pi_durable, :models, ALL_IDS) do
      # Workspace Claude subscription credential -> only anthropic/*, never anthropic-api/* or other providers.
      stub_catalogue(signed_in: [])
      @workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in",
        secret: { "key" => "sk-ant-oat01-#{"a" * 40}" })
      @agent.update!(model: OPUS[:id])

      assert_equal [ OPUS[:id], SONNET[:id], HAIKU[:id] ], ModelCatalog.choices(workspace: @workspace, agent: @agent).map(&:id)
      get agent_path(@agent)
      assert_response :success
      assert_select "#agent_model_empty", 0
      assert_equal [ OPUS[:id], SONNET[:id], HAIKU[:id] ],
        css_select("select[name='agent[model]'] option").map { it["value"] }

      # Install ChatGPT subscription only -> only openai-codex/*, never openai/* or anthropic/*.
      @workspace.credentials.destroy_all
      stub_catalogue(signed_in: %w[ openai-codex ])
      @agent.update!(model: SOL_SUB[:id])

      assert_equal [ SOL_SUB[:id] ], ModelCatalog.choices(workspace: @workspace, agent: @agent).map(&:id)
      get agent_path(@agent)
      assert_response :success
      assert_equal [ SOL_SUB[:id] ], css_select("select[name='agent[model]'] option").map { it["value"] }

      # Install Google AI Ultra subscription only -> only google-ai-ultra/*.
      stub_catalogue(signed_in: %w[ google-ai-ultra ])
      @agent.update!(model: NEON[:id])

      assert_equal [ NEON[:id] ], ModelCatalog.choices(workspace: @workspace, agent: @agent).map(&:id)
    end
  end

  test "with API key only, picker shows only models backed by that API key" do
    with_setting(:pi_durable, :models, ALL_IDS) do
      # Workspace Anthropic API key -> only anthropic-api/*, never anthropic/* subscription routes.
      stub_catalogue(signed_in: [])
      @workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key",
        secret: { "key" => "sk-ant-api03-made-up-test-key-0000" })
      @agent.update!(model: OPUS_API[:id])

      assert_equal [ OPUS_API[:id], SONNET_API[:id] ], ModelCatalog.choices(workspace: @workspace, agent: @agent).map(&:id)
      get agent_path(@agent)
      assert_response :success
      assert_select "#agent_model_empty", 0
      assert_equal [ OPUS_API[:id], SONNET_API[:id] ],
        css_select("select[name='agent[model]'] option").map { it["value"] }

      # Workspace OpenAI API key -> only openai/*, never openai-codex/*.
      @workspace.credentials.destroy_all
      @workspace.credentials.create!(kind: "openai_key", name: "OpenAI API key",
        secret: { "key" => "sk-proj-made-up-test-key-000000" })
      @agent.update!(model: SOL_API[:id])

      assert_equal [ SOL_API[:id] ], ModelCatalog.choices(workspace: @workspace, agent: @agent).map(&:id)
      get agent_path(@agent)
      assert_response :success
      assert_equal [ SOL_API[:id] ], css_select("select[name='agent[model]'] option").map { it["value"] }

      # Install-level pasted Anthropic API key (reported in signedIn) -> only anthropic-api/*.
      @workspace.credentials.destroy_all
      stub_catalogue(signed_in: %w[ anthropic-api ])
      @agent.update!(model: SONNET_API[:id])

      assert_equal [ OPUS_API[:id], SONNET_API[:id] ], ModelCatalog.choices(workspace: @workspace, agent: @agent).map(&:id)
    end
  end

  test "with gateway credential, picker shows only the gateway's model ids" do
    stub_catalogue(signed_in: [])
    gateway = @workspace.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => "synthetic-gateway-key-1234", "base_url" => "https://gateway.example.test/v1",
                "models" => %w[ bedrock/claude-opus-5-5 custom/claude-haiku-5-5 ] })

    with_setting(:pi_durable, :models, ALL_IDS) do
      @agent.update!(model: "own-gateway/bedrock/claude-opus-5-5")

      # Real Credential#gateway_model_ids (fetched models) -> only own-gateway/* routes for those ids.
      expected = %w[ own-gateway/bedrock/claude-opus-5-5 own-gateway/custom/claude-haiku-5-5 ]
      assert_equal expected, ModelCatalog.choices(workspace: @workspace, agent: @agent).map(&:id)
      get agent_path(@agent)
      assert_response :success
      assert_select "#agent_model_empty", 0
      assert_equal expected, css_select("select[name='agent[model]'] option").map { it["value"] }

      # Real Credential#gateway_model_ids fallback when secret["models"] is absent -> GATEWAY_MODELS.keys.
      gateway.update!(secret: gateway.secret.except("models"))
      fallback = Credential::GATEWAY_MODELS.keys.map { "#{Credential::OWN_GATEWAY_PROVIDER}/#{it}" }
      assert_equal fallback, ModelCatalog.choices(workspace: @workspace, agent: @agent).map(&:id)

      # Gateway with no discovered models -> empty state instead of a dropdown.
      with_gateway_model_ids([]) do
        assert_empty ModelCatalog.choices(workspace: @workspace, agent: @agent)
        get agent_path(@agent)
        assert_response :success
        assert_select "select[name='agent[model]']", 0
        assert_select "#agent_model_empty a[href=?]", workspace_credentials_path(@workspace),
          text: "Connect a subscription, API key or gateway"
      end
    end
  end

  test "with install-wide AI gateway, picker shows only the install gateway's models" do
    stub_catalogue(signed_in: [])
    @workspace.update!(gateway_only: true)

    with_setting(:pi_durable, :models, ALL_IDS) do
      @agent.update!(model: GW_OPUS[:id])
      assert_equal [ GW_OPUS[:id], GW_SONNET[:id] ], ModelCatalog.choices(workspace: @workspace, agent: @agent).map(&:id)
      get agent_path(@agent)
      assert_response :success
      assert_select "#agent_model_empty", 0
      assert_equal [ GW_OPUS[:id], GW_SONNET[:id] ],
        css_select("select[name='agent[model]'] option").map { it["value"] }
    end
  end

  test "when a setup exists, an agent on an unoffered model keeps it selected so saving settings does not change it" do
    stub_catalogue(signed_in: [])
    @workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in",
      secret: { "key" => "sk-ant-oat01-#{"a" * 40}" })

    with_setting(:pi_durable, :models, ALL_IDS) do
      @agent.update!(model: SOL_SUB[:id])
      get agent_path(@agent)
      assert_response :success
      assert_select "select[name='agent[model]'] option[selected][value=?]", SOL_SUB[:id]
      assert_equal [ OPUS[:id], SONNET[:id], HAIKU[:id], SOL_SUB[:id] ],
        css_select("select[name='agent[model]'] option").map { it["value"] }

      patch agent_path(@agent), params: { agent: { model: SOL_SUB[:id], title: "Travel" } }
      assert_equal [ SOL_SUB[:id], "Travel" ], @agent.reload.slice(:model, :title).values
    end
  end

  private
    def stub_catalogue(signed_in:)
      stub_request(:get, "#{SIDECAR}/v1/models").with(headers: { "Authorization" => "Bearer #{SIDECAR_TOKEN}" })
        .to_return(body: { models: ALL_MODELS, signedIn: signed_in }.to_json)
    end

    def with_gateway_model_ids(ids)
      had = Credential.method_defined?(:gateway_model_ids)
      original = Credential.instance_method(:gateway_model_ids) if had
      Credential.define_method(:gateway_model_ids) { ids }
      yield
    ensure
      if had
        Credential.define_method(:gateway_model_ids, original)
      elsif Credential.method_defined?(:gateway_model_ids)
        Credential.remove_method(:gateway_model_ids)
      end
    end
end
