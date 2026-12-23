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

  test "a gateway's address is https to a named host, with an optional safe path prefix and no userinfo, query or fragment" do
    gateway = ->(url, key = GATEWAY_KEY) { @user.credentials.build(kind: "gateway", name: "AI gateway", secret: { "key" => key, "base_url" => url }) }

    [ "https://gateway.example.test", "https://gateway.example.test/", "https://gateway.example.test/v1", "https://gateway.example.test/v1/",
      "https://gateway.example.test/v1/messages", "https://gateway.example.test/v1/messages/", "https://gateway.example.test:8443",
      "https://gateway.example.test/anthropic", "https://gateway.example.test/anthropic/",
      "https://gateway.example.test/team/claude/v1", "https://gateway.example.test/team/claude/v1/",
      "https://gateway.example.test/team/claude/v1/messages", "https://gateway.example.test/team/claude/v1/messages/",
      "gateway.example.test", "gateway.example.test/v1", "gateway.example.test/anthropic", "gateway.example.test/team/claude/v1/messages" ].each do |url|
      assert gateway.(url).valid?, url
    end
    bare = gateway.("gateway.example.test")
    assert bare.valid?
    assert_equal "https://gateway.example.test", bare.base_url

    [ nil, "", "http://gateway.example.test", "http://gateway.example.test/anthropic", "ftp://gateway.example.test", "https://localhost", "localhost", "not a url",
      "https://gateway", "gateway", "https://127.0.0.1", "127.0.0.1", "https://10.0.0.9", "10.0.0.9", "https://10.0.0.9/anthropic", "https://[::1]",
      "https://user:pass@gateway.example.test", "https://user:pass@gateway.example.test/anthropic",
      "https://gateway.example.test?key=1", "https://gateway.example.test/anthropic?key=1",
      "https://gateway.example.test#x", "https://gateway.example.test/anthropic#x",
      # Unsafe paths: traversal, empty segments, encoded or non-path characters, or overlong paths.
      "https://gateway.example.test/.", "https://gateway.example.test/..", "https://gateway.example.test/team/./claude",
      "https://gateway.example.test/team/../other", "https://gateway.example.test//anthropic", "https://gateway.example.test/team//claude",
      "https://gateway.example.test/team/%2e%2e/other", "https://gateway.example.test/team;a=b", "https://gateway.example.test/#{"a" * 257}",
      # Names that reach this machine or the install's network, and numbers in disguise.
      "https://0x7f.0.0.1/", "https://0177.0.0.1/", "https://2130706433/", "https://127.1/", "https://localhost./", "https://gateway.example.test./",
      "https://x.localhost/", "https://gitea.internal/", "https://gitea.internal/anthropic", "https://printer.local/", "https://169.254.169.254.nip.io/" ].each do |url|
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

  test "gateway_refusal asks the gateway's list for names, then sends a short real message on the first, with the key in the configured header only" do
    gateway = new_gateway
    models = stub_request(:get, "https://gateway.example.test/v1/models")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
        body: { data: [ { id: "custom/claude-opus-5-5" }, { id: "bedrock/claude-sonnet-5-5" } ] }.to_json)
    gateway_answers(200)

    with_public_resolver { assert_nil gateway.gateway_refusal }

    assert_requested models, times: 1
    assert_requested(:post, "https://gateway.example.test/v1/messages", times: 1) do |request|
      body = JSON.parse(request.body)
      request.headers["Apikey"] == GATEWAY_KEY && request.headers["Anthropic-Version"] == "2023-06-01" &&
        request.headers["Content-Type"] == "application/json" && request.headers["X-Api-Key"].nil? && request.headers["Authorization"].nil? &&
        body["model"] == "custom/claude-opus-5-5" && body["max_tokens"] == 1 &&
        body["output_config"] == { "effort" => "low" } &&
        body["tools"].is_a?(Array) && body["tools"].size == 1 && body["tools"].first["name"] == "ping" &&
        body["messages"] == [ { "role" => "user", "content" => "hi" } ]
    end
    assert_equal %w[ custom/claude-opus-5-5 bedrock/claude-sonnet-5-5 ], gateway.gateway_model_ids, "kept for saving"
    assert_equal "custom/claude-opus-5-5", gateway.verified_gateway_model
    assert gateway.new_record?, "asking saves nothing"
  end

  test "gateway_refusal tries current model then Opus 5.6, Opus 5.5, Sonnet 5.5, Haiku 5.5 when the list doesn't load, and keeps no list" do
    gateway = new_gateway
    stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 403, body: { error: "no" }.to_json)
    seen = []
    stub_request(:post, "https://gateway.example.test/v1/messages").to_return do |request|
      model = JSON.parse(request.body)["model"]
      seen << model
      if model == "bedrock/claude-opus-5-5"
        { status: 200, headers: { "Content-Type" => "application/json" }, body: { id: "msg_1", type: "message", model: model, content: [ { type: "text", text: "ok" } ] }.to_json }
      else
        { status: 503, headers: { "Content-Type" => "application/json" }, body: { error: "unknown model" }.to_json }
      end
    end

    with_public_resolver { assert_nil gateway.gateway_refusal(current_model: "anthropic/claude-opus-5-6") }

    assert_equal %w[ bedrock/claude-opus-5-6 claude-opus-5-6 bedrock/claude-opus-5-5 ], seen
    assert_equal "bedrock/claude-opus-5-5", gateway.verified_gateway_model
    assert_not gateway.gateway_models_fetched?
    assert_equal Credential::GATEWAY_MODELS.keys, gateway.gateway_model_ids
  end

  test "gateway_refusal tries a non-Opus current model before Opus 5.6, Opus 5.5, Sonnet 5.5 and Haiku 5.5" do
    gateway = new_gateway
    stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 404)
    seen = []
    stub_request(:post, "https://gateway.example.test/v1/messages").to_return do |request|
      model = JSON.parse(request.body)["model"]
      seen << model
      if model == "claude-sonnet-5-6"
        { status: 200, headers: { "Content-Type" => "application/json" }, body: { id: "msg_1", type: "message", model: model, content: [ { type: "text", text: "ok" } ] }.to_json }
      else
        { status: 404, headers: { "Content-Type" => "application/json" }, body: { error: "not found" }.to_json }
      end
    end

    with_public_resolver { assert_nil gateway.gateway_refusal(current_model: "anthropic/claude-sonnet-5-6") }

    assert_equal %w[ bedrock/claude-sonnet-5-6 claude-sonnet-5-6 ], seen
    assert_equal "claude-sonnet-5-6", gateway.verified_gateway_model
    assert_includes gateway.gateway_model_ids, "claude-sonnet-5-6"
  end

  test "gateway_refusal: 400 never counts as proof of a good key, 401/403 at any point refuses, and unknown models stop cleanly with GATEWAY_NO_MODEL" do
    refused = "Your gateway refused this key. Acorn sends it in the header named apikey. Check that your gateway accepts it there."
    unreachable = "We couldn’t reach your gateway. Check the address and try again."
    not_one = "That address answered, but it isn’t an AI gateway we can use. Check it and try again."
    no_model = "None of our Claude models answered on this gateway. Check which Claude models it serves and try again."
    stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 404)
    html = { "Content-Type" => "text/html" }

    { [ 401 ] => refused, [ 403 ] => refused,
      [ 400 ] => not_one, [ 422 ] => not_one,
      [ 302, { "Location" => "https://other.example.test/login" }, "" ] => not_one, [ 200, html, "<html>sign in</html>" ] => not_one,
      [ 200, { "Content-Type" => "text/plain" }, "ok" ] => not_one, [ 200, {}, "" ] => not_one,
      [ 200, { "Content-Type" => "application/json" }, { error: "invalid key" }.to_json ] => not_one,
      [ 200, { "Content-Type" => "application/json" }, { type: "error", error: { message: "bad" } }.to_json ] => not_one,
      [ 404, html, "<html>not found</html>" ] => not_one,
      [ 500 ] => unreachable, [ 502, html, "<html>bad gateway</html>" ] => unreachable,
      [ 503, html, "<html>service unavailable</html>" ] => unreachable,
      [ 404 ] => no_model, [ 503 ] => no_model,
      [ 200 ] => nil }.each do |(status, headers, body), expected|
      gateway_answers(status, headers:, body:)
      with_public_resolver do
        refusal = new_gateway.gateway_refusal
        expected.nil? ? assert_nil(refusal, status.to_s) : assert_equal(expected, refusal, status.to_s)
      end
    end
    assert_not_requested :get, "https://other.example.test/login"

    # 401 on a second candidate after a 503 unknown-model answer still refuses the key.
    calls = 0
    stub_request(:post, "https://gateway.example.test/v1/messages").to_return do
      calls += 1
      calls == 1 ? { status: 503, headers: { "Content-Type" => "application/json" }, body: { error: "unknown" }.to_json }
                 : { status: 401, headers: { "Content-Type" => "application/json" }, body: { error: "bad key" }.to_json }
    end
    with_public_resolver { assert_equal refused, new_gateway.gateway_refusal }
    assert_equal 2, calls
  end

  test "gateway_refusal: no connection, a timeout or a TLS error is an unreachable gateway" do
    stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 404)

    [ Errno::ECONNREFUSED, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError ].each do |error|
      stub = stub_request(:post, "https://gateway.example.test/v1/messages").to_raise(error)
      with_public_resolver { assert_equal "We couldn’t reach your gateway. Check the address and try again.", new_gateway.gateway_refusal, error.name }
      remove_request_stub(stub)
    end
  end

  test "gateway_refusal: an answer Net::HTTP can't read, from the list or the message, isn't a gateway's, and raises nothing" do
    [ Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::DataError ].each do |error|
      models = stub_request(:get, "https://gateway.example.test/v1/models").to_raise(error)
      message = stub_request(:post, "https://gateway.example.test/v1/messages").to_raise(error)
      with_public_resolver { assert_equal "That address answered, but it isn’t an AI gateway we can use. Check it and try again.", new_gateway.gateway_refusal, error.name }
      remove_request_stub(models)
      remove_request_stub(message)
    end
  end

  test "gateway_refusal: a name that doesn't resolve, or resolves to a private address, is an unreachable gateway, and no key leaves" do
    unreachable = "We couldn’t reach your gateway. Check the address and try again."

    resolving_to(-> { raise SocketError, "getaddrinfo: Name or service not known" }) do
      assert_equal unreachable, new_gateway.gateway_refusal, "DNS"
    end
    %w[ 127.0.0.1 10.0.0.9 169.254.169.254 198.18.0.1 ::1 64:ff9b::7f00:1 ].each do |address|
      resolving_to(-> { [ address ] }) { assert_equal unreachable, new_gateway.gateway_refusal, address }
    end
    assert_not_requested :get, "https://gateway.example.test/v1/models"
    assert_not_requested :post, "https://gateway.example.test/v1/messages"
  end

  test "gateway_refusal does not save on a 503 even when /v1/models succeeded" do
    stub_request(:get, "https://gateway.example.test/v1/models")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: [ { id: "bedrock/claude-opus-5-5" } ] }.to_json)
    gateway_answers(503, body: { error: "unknown model" }.to_json)

    with_public_resolver do
      assert_equal Credential::GATEWAY_NO_MODEL, new_gateway.gateway_refusal
    end
  end

  test "gateway_refusal: the list loads, but the message is refused, so the key is" do
    stub_request(:get, "https://gateway.example.test/v1/models")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: [ { id: "bedrock/claude-opus-5-5" } ] }.to_json)
    gateway_answers(401)

    with_public_resolver do
      assert_equal "Your gateway refused this key. Acorn sends it in the header named apikey. Check that your gateway accepts it there.", new_gateway.gateway_refusal
    end
  end

  test "gateway_refusal names the configured header only when the gateway refuses the key with 401 or 403" do
    stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 404)

    [ 401, 403 ].each do |status|
      gateway_answers(status)
      with_public_resolver do
        assert_equal "Your gateway refused this key. Acorn sends it in the header named apikey. Check that your gateway accepts it there.",
          new_gateway.gateway_refusal, "default header on HTTP #{status}"
        with_setting(:gateway, :header, "x-gateway-key") do
          assert_equal "Your gateway refused this key. Acorn sends it in the header named x-gateway-key. Check that your gateway accepts it there.",
            new_gateway.gateway_refusal, "configured header on HTTP #{status}"
        end
      end
    end
  end

  test "a wrong gateway address keeps its own message and never mentions the key header" do
    bad = @agent.workspace.credentials.new(kind: "gateway", name: "Gateway", secret: { "key" => GATEWAY_KEY, "base_url" => "http://gateway.example.test/anthropic" })
    assert_not bad.valid?
    assert_equal [ "That doesn’t look like a gateway address. It starts with https:// and names the gateway." ], bad.errors.full_messages
    assert_not_includes bad.errors.full_messages.to_sentence, AiGateway.header

    stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 404)
    gateway_answers(200, headers: { "Content-Type" => "text/html" }, body: "<html>not a gateway</html>")
    with_public_resolver do
      refusal = new_gateway.gateway_refusal
      assert_equal "That address answered, but it isn’t an AI gateway we can use. Check it and try again.", refusal
      assert_not_includes refusal, AiGateway.header
    end
  end

  test "an unreachable gateway keeps its own message and never mentions the key header" do
    stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 404)
    stub = stub_request(:post, "https://gateway.example.test/v1/messages").to_raise(Net::OpenTimeout)
    with_public_resolver do
      refusal = new_gateway.gateway_refusal
      assert_equal "We couldn’t reach your gateway. Check the address and try again.", refusal
      assert_not_includes refusal, AiGateway.header
    end
    remove_request_stub(stub)
  end

  test "gateway_refusal logs why without the key, whatever the gateway answers" do
    stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 401, body: { error: "bad key #{GATEWAY_KEY}" }.to_json)
    log = ""
    [ [ 401, {}, { error: "bad key #{GATEWAY_KEY}" }.to_json ], [ 200, { "Content-Type" => "text/html" }, "<p>#{GATEWAY_KEY}</p>" ], [ 503 ] ].each do |status, headers, body|
      gateway_answers(status, headers:, body:)
      log += capture_log { with_public_resolver { assert new_gateway.gateway_refusal } }
    end
    log += capture_log { resolving_to(-> { [ "10.0.0.9" ] }) { assert new_gateway.gateway_refusal } }

    assert_match(/Gateway key check refused: HTTP 401/, log)
    assert_match(/Gateway key check refused: McpServer::Address::Refused/, log)
    assert_not_includes log, GATEWAY_KEY
  end

  test "gateway_refusal appends /v1/models and /v1/messages cleanly to path prefixes, /v1 and /v1/messages, and still refuses redirects and private IPs" do
    cases = {
      "https://gateway.example.test/anthropic" => "https://gateway.example.test/anthropic",
      "https://gateway.example.test/anthropic/" => "https://gateway.example.test/anthropic",
      "https://gateway.example.test/team/claude/v1" => "https://gateway.example.test/team/claude",
      "https://gateway.example.test/team/claude/v1/" => "https://gateway.example.test/team/claude",
      "https://gateway.example.test/team/claude/v1/messages" => "https://gateway.example.test/team/claude",
      "https://gateway.example.test/team/claude/v1/messages/" => "https://gateway.example.test/team/claude",
      "https://gateway.example.test/v1/messages" => "https://gateway.example.test",
      "https://gateway.example.test/v1/messages/" => "https://gateway.example.test"
    }

    cases.each do |entered, prefix|
      WebMock.reset_executed_requests!
      models_stub = stub_request(:get, "#{prefix}/v1/models")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: [ { id: "bedrock/claude-opus-5-5" } ] }.to_json)
      messages_stub = stub_request(:post, "#{prefix}/v1/messages")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { id: "msg_1", type: "message", model: "bedrock/claude-opus-5-5", content: [ { type: "text", text: "ok" } ] }.to_json)

      gateway = @agent.workspace.credentials.new(kind: "gateway", name: "Gateway", secret: { "key" => GATEWAY_KEY, "base_url" => entered })
      assert gateway.valid?, entered
      with_public_resolver { assert_nil gateway.gateway_refusal, entered }
      assert_requested models_stub, times: 1
      assert_requested messages_stub, times: 1
      remove_request_stub(models_stub)
      remove_request_stub(messages_stub)
      WebMock.reset_executed_requests! # several addresses share a prefix; each is counted on its own
    end

    redirect_models = stub_request(:get, "https://gateway.example.test/anthropic/v1/models").to_return(status: 302, headers: { "Location" => "https://other.example.test/login" })
    redirect_messages = stub_request(:post, "https://gateway.example.test/anthropic/v1/messages").to_return(status: 302, headers: { "Location" => "https://other.example.test/login" })
    pathed = @agent.workspace.credentials.new(kind: "gateway", name: "Gateway", secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test/anthropic" })
    with_public_resolver do
      assert_equal "That address answered, but it isn’t an AI gateway we can use. Check it and try again.", pathed.gateway_refusal
    end
    assert_not_requested :any, "https://other.example.test/login"
    remove_request_stub(redirect_models)
    remove_request_stub(redirect_messages)

    resolving_to(-> { [ "10.0.0.9" ] }) do
      assert_equal "We couldn’t reach your gateway. Check the address and try again.", pathed.gateway_refusal
    end
  end

  test "refresh_gateway_models! keeps verified_model when /v1/models cannot be read" do
    gateway = @agent.workspace.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test", "verified_model" => "bedrock/claude-opus-5-6" })
    stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 404, body: "not found")

    with_public_resolver { gateway.refresh_gateway_models! }

    assert_equal "bedrock/claude-opus-5-6", gateway.reload.verified_gateway_model
    assert_includes gateway.gateway_model_ids, "bedrock/claude-opus-5-6"
  end

  private
    def new_gateway
      @agent.workspace.credentials.new(kind: "gateway", name: "Gateway", secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test" })
    end

    def gateway_answers(status, headers: nil, body: nil)
      default_body = status.between?(200, 299) ? { id: "msg_1", type: "message", model: "bedrock/claude-opus-5-5", content: [ { type: "text", text: "ok" } ] }.to_json : { type: "error" }.to_json
      stub_request(:post, "https://gateway.example.test/v1/messages")
        .to_return(status:, headers: headers || { "Content-Type" => "application/json" }, body: body || default_body)
    end

    def resolving_to(addresses)
      previous = McpServer::Address.resolver
      McpServer::Address.resolver = ->(_host) { addresses.call }
      yield
    ensure
      McpServer::Address.resolver = previous
    end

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
