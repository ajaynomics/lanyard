require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class CredentialTest < ActiveSupport::TestCase
  include AgentTestHelper

  # Made up: never a real key in a test.
  CLAUDE_KEY = "sk-ant-api03-made-up-for-tests-only".freeze
  CLAUDE_SIGN_IN = "sk-ant-oat01-made-up-for-tests-only".freeze
  GATEWAY_KEY = "gw-made-up-key-1234".freeze
  OPENAI_KEY = "sk-proj-made-up-for-tests-only-0123".freeze

  setup do
    @agent = create_user.agents.sole
    @agent.update_column(:model, "anthropic/claude-opus-5-5")
    @user = @agent.user
  end

  test "the secret is sealed in the database and reads back whole" do
    credential = @user.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })

    raw = Credential.connection.select_value("SELECT secret FROM credentials WHERE id = #{credential.id}")
    assert_not_includes raw, CLAUDE_KEY
    assert_equal({ "key" => CLAUDE_KEY }, credential.reload.secret)
    assert_not Credential.type_for_attribute(:secret).support_unencrypted_data?, "plaintext is never read as a secret"
  end

  test "a person, a workspace or an assistant owns one, and it goes with its owner" do
    owners = [ @user, @agent.workspace, @agent ]
    owners.each { it.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => OPENAI_KEY }) }

    assert_equal owners.map { it.class.name }.sort, Credential.pluck(:owner_type).sort
    assert_difference -> { Credential.count }, -1 do
      @agent.destroy!
    end
  end

  test "the secret never shows in inspect or logs" do
    credential = @agent.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })

    assert_not_includes credential.inspect, CLAUDE_KEY
    assert_includes Credential.filter_attributes, :secret
  end

  test "a kind it doesn't know, a key that isn't its kind's, a missing secret and a repeated name are refused" do
    assert_not @user.credentials.build(kind: "ai_gateway", name: "x", secret: { "key" => CLAUDE_KEY }).valid?
    assert_not @user.credentials.build(kind: "openai_key", name: "x", secret: nil).valid?
    assert_not @user.credentials.build(kind: "anthropic_key", name: "x", secret: { "key" => CLAUDE_SIGN_IN }).valid?, "a sign-in token is not an API key"
    assert_not @user.credentials.build(kind: "claude_sub", name: "x", secret: { "key" => CLAUDE_KEY }).valid?, "nor an API key a sign-in"
    assert_not @user.credentials.build(kind: "openai_key", name: "x", secret: { "key" => CLAUDE_KEY }).valid?, "nor a Claude key OpenAI's"

    @user.credentials.create!(kind: "openai_key", name: "Work", secret: { "key" => OPENAI_KEY })
    assert_not @user.credentials.build(kind: "openai_key", name: " Work ", secret: { "key" => OPENAI_KEY }).valid?
  end

  test "its own wins over its workspace's, which wins over the workspace owner's" do
    owner = @agent.workspace.owner
    assert_equal add(owner, "Account"), @agent.thinking_credential_for
    assert_equal add(@agent.workspace, "Workspace"), @agent.thinking_credential_for
    assert_equal add(@agent, "Assistant"), @agent.thinking_credential_for
    assert_equal @agent.thinking_credential_for, @agent.thinking_credential
  end

  test "only a credential that suits the model counts: an OpenAI key is no Claude credential, nor a Claude one GPT's" do
    openai = @agent.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => OPENAI_KEY })

    assert_nil @agent.thinking_credential_for("anthropic/claude-opus-5-5")
    assert_nil @agent.thinking_credential_for("anthropic-api/claude-opus-5-5")
    assert_equal openai, @agent.thinking_credential_for("openai-codex/gpt-5.5")

    claude = add(@agent.workspace.owner, "Account")
    assert_equal claude, @agent.thinking_credential_for("anthropic/claude-opus-5-5"), "the owner's Claude key, though the agent has a key of its own"
    assert_equal openai, @agent.thinking_credential_for("openai/gpt-5.5")
    assert_nil @agent.thinking_credential_for("gateway/bedrock/claude-opus-5-5"), "the AI gateway is the install's alone"
    assert_nil @agent.thinking_credential_for("local/stand-in")
  end

  test "a gateway of one's own is an address and a key, sealed together, and runs Claude's models" do
    gateway = @agent.workspace.credentials.create!(kind: "gateway", name: "AI gateway",
      secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test" })

    raw = Credential.connection.select_value("SELECT secret FROM credentials WHERE id = #{gateway.id}")
    assert_not_includes raw, GATEWAY_KEY
    assert_not_includes raw, "gateway.example.test"
    assert_equal [ GATEWAY_KEY, "https://gateway.example.test" ], [ gateway.reload.key, gateway.base_url ]
    assert_equal gateway, @agent.thinking_credential_for("anthropic/claude-opus-5-5")
    assert_nil @agent.thinking_credential_for("openai/gpt-5.5")
    assert_nil @agent.thinking_credential_for("gateway/bedrock/claude-opus-5-5"), "the install's gateway models stay the install's"
  end

  # One list of the gateway's models, config/gateway-models.json,
  # which the sidecar routes by too (agent/ai-gateway.mjs GATEWAY_MODELS).
  test "a gateway runs only the Claude models it serves; any Claude plan or key runs the rest" do
    assert_equal %w[ claude_sub anthropic_key ], Credential.kinds_for("anthropic/claude-fable-5-2")
    assert_equal %w[ claude_sub anthropic_key ], Credential.kinds_for("anthropic-api/claude-fable-5-2")
    %w[ claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5 ].each do |model|
      assert_equal %w[ claude_sub anthropic_key gateway ], Credential.kinds_for("anthropic/#{model}"), model
    end
  end

  test "a Claude plan and a gateway saved after it: an agent on a model the gateway doesn't serve runs on the plan" do
    plan = @agent.workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in", secret: { "key" => CLAUDE_SIGN_IN })
    gateway = @agent.workspace.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test" })

    assert_equal plan, @agent.thinking_credential_for("anthropic/claude-fable-5-2")
    assert_equal gateway, @agent.thinking_credential_for("anthropic/claude-opus-5-5"), "the gateway, saved last, for a model it serves"
  end

  test "every gateway route the install offers is one the gateway's list serves" do
    served = JSON.parse(Rails.root.join("config/gateway-models.json").read)
    routes = Rails.root.join("config/pi_durable.yml").read.scan(%r{^\s*- gateway/(\S+)$}).flatten.uniq

    assert_not_empty routes
    assert_empty routes - served.keys
  end

  test "a gateway's address is https to a named host, with nothing in it but the address" do
    gateway = ->(url, key = GATEWAY_KEY) { @user.credentials.build(kind: "gateway", name: "AI gateway", secret: { "key" => key, "base_url" => url }) }

    [ "https://gateway.example.test", "https://gateway.example.test/", "https://gateway.example.test/v1", "https://gateway.example.test:8443",
      "gateway.example.test", "gateway.example.test/v1" ].each do |url|
      assert gateway.(url).valid?, url
    end
    bare = gateway.("gateway.example.test")
    assert bare.valid?
    assert_equal "https://gateway.example.test", bare.base_url

    [ nil, "", "http://gateway.example.test", "ftp://gateway.example.test", "https://localhost", "localhost", "not a url",
      "https://gateway", "gateway", "https://127.0.0.1", "127.0.0.1", "https://10.0.0.9", "10.0.0.9", "https://[::1]", "https://user:pass@gateway.example.test",
      "https://gateway.example.test?key=1", "https://gateway.example.test#x", "https://gateway.example.test/other",
      # Names that reach this machine or the install's network, and numbers in disguise.
      "https://0x7f.0.0.1/", "https://0177.0.0.1/", "https://2130706433/", "https://127.1/", "https://localhost./", "https://gateway.example.test./",
      "https://x.localhost/", "https://gitea.internal/", "https://printer.local/", "https://169.254.169.254.nip.io/" ].each do |url|
      assert_not gateway.(url).valid?, url.inspect
    end
    [ nil, "short", "has a space in it", "x" * 513 ].each do |key|
      assert_not gateway.("https://gateway.example.test", key).valid?, key.inspect
    end
  end

  test "another account's credential is never found" do
    add(create_user(name: "Maya"), "Maya's")

    assert_nil @agent.thinking_credential_for
  end

  test "someone else in the workspace never lends their personal credential" do
    robin = create_user(name: "Robin")
    @agent.workspace.memberships.create!(user: robin, role: "member")
    add(robin, "Robin's")

    assert_nil @agent.thinking_credential_for
  end

  test "gateway_model_ids returns empty for non-gateway credentials and falls back to fixed routes when uncached" do
    claude = add(@agent.workspace, "Claude API key")
    assert_equal [], claude.gateway_model_ids

    gateway = @agent.workspace.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test" })
    assert_equal Credential::GATEWAY_MODELS.keys, gateway.gateway_model_ids
  end

  test "refresh_gateway_models! fetches GET /v1/models with the configured header only, caches ids, and updates on refresh" do
    gateway = @agent.workspace.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test/v1/" })
    seen_headers = []
    with_public_resolver do
      first = stub_request(:get, "https://gateway.example.test/v1/models").with { |req| seen_headers << req.headers; true }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
          body: { data: [ { id: "bedrock/claude-sonnet-5-5" }, { id: "custom/claude-opus-4-6" } ] }.to_json)

      assert_equal %w[ bedrock/claude-sonnet-5-5 custom/claude-opus-4-6 ], gateway.refresh_gateway_models!
      assert_equal %w[ bedrock/claude-sonnet-5-5 custom/claude-opus-4-6 ], gateway.reload.gateway_model_ids
      assert gateway.gateway_models_fetched?
      assert_equal GATEWAY_KEY, seen_headers.last["Apikey"]
      assert_nil seen_headers.last["X-Api-Key"]
      assert_nil seen_headers.last["Authorization"]

      remove_request_stub(first)
      with_setting(:gateway, :header, "x-gateway-key") do
        stub_request(:get, "https://gateway.example.test/v1/models").with { |req| seen_headers << req.headers; true }
          .to_return(status: 200, headers: { "Content-Type" => "application/json" },
            body: { data: [ { id: "bedrock/claude-haiku-5-5" } ] }.to_json)

        assert_equal %w[ bedrock/claude-haiku-5-5 ], gateway.refresh_gateway_models!
        assert_equal %w[ bedrock/claude-haiku-5-5 ], gateway.reload.gateway_model_ids
        assert_equal GATEWAY_KEY, seen_headers.last["X-Gateway-Key"]
        assert_nil seen_headers.last["Apikey"]
      end
    end
  end

  test "refresh_gateway_models! falls back to fixed routes and logs loudly without the key on HTTP error, redirect, empty list, or private IP" do
    gateway = @agent.workspace.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test", "models" => %w[ custom/stale ] })

    with_public_resolver do
      stub = stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 503, body: "down")
      log = capture_log { assert_equal Credential::GATEWAY_MODELS.keys, gateway.refresh_gateway_models! }
      assert_equal Credential::GATEWAY_MODELS.keys, gateway.reload.gateway_model_ids
      assert_not gateway.gateway_models_fetched?
      assert_match(/Gateway models fetch failed: HTTP 503/, log)
      assert_not_includes log, GATEWAY_KEY
      remove_request_stub(stub)

      stub = stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 302, headers: { "Location" => "https://other.example.test/login" })
      log = capture_log { assert_equal Credential::GATEWAY_MODELS.keys, gateway.refresh_gateway_models! }
      assert_match(/Gateway models fetch failed: HTTP 302/, log)
      assert_not_includes log, GATEWAY_KEY
      assert_not_requested :get, "https://other.example.test/login"
      remove_request_stub(stub)

      stub = stub_request(:get, "https://gateway.example.test/v1/models")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: [] }.to_json)
      log = capture_log { assert_equal Credential::GATEWAY_MODELS.keys, gateway.refresh_gateway_models! }
      assert_match(/Gateway models fetch failed: empty model list/, log)
      assert_not_includes log, GATEWAY_KEY
      remove_request_stub(stub)
    end

    # Private / reserved IP from DNS is refused before any HTTP request leaves.
    for_private = ->(address) do
      resolver, McpServer::Address.resolver = McpServer::Address.resolver, ->(_host) { [ address ] }
      log = capture_log { assert_equal Credential::GATEWAY_MODELS.keys, gateway.refresh_gateway_models! }
      assert_match(/Gateway models fetch failed:/, log)
      assert_not_includes log, GATEWAY_KEY
      assert_requested :get, "https://gateway.example.test/v1/models", times: 3
    ensure
      McpServer::Address.resolver = resolver
    end
    %w[ 127.0.0.1 10.0.0.9 198.18.0.1 224.0.0.1 64:ff9b::7f00:1 ].each(&for_private)
  end

  private
    def add(owner, name)
      owner.credentials.create!(kind: "anthropic_key", name:, secret: { "key" => CLAUDE_KEY })
    end

    def with_public_resolver
      previous = McpServer::Address.resolver
      McpServer::Address.resolver = ->(_host) { [ "93.184.216.34" ] }
      yield
    ensure
      McpServer::Address.resolver = previous
    end

    def capture_log
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output)
      Rails.logger.broadcast_to(logger)
      yield
      output.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end
end
