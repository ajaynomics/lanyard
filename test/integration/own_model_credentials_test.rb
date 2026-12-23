require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A workspace's own model sign-in or key (Credential), added by its owner on
# its Models page, and handed to the sidecar at each model request in place of
# the install's (POST /agent/accesses, modelCredential). Every key is made up.
class OwnModelCredentialsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  CLAUDE_KEY = "sk-ant-api03-made-up-for-tests-only-wxyz".freeze
  GATEWAY_KEY = "gw-made-up-key-4321".freeze
  OPENAI_KEY = "sk-proj-made-up-for-tests-only-0123".freeze
  CLAUDE_SIGN_IN = "sk-ant-oat01-made-up-for-tests-only-wxyz".freeze
  CLAUDE = "anthropic/claude-opus-5-5".freeze
  OPUS_5_6 = "anthropic/claude-opus-5-6".freeze
  # A made-up gateway's, and the words for why one won't take a key.
  MODELS = "https://gateway.example.test/v1/models".freeze
  MESSAGES = "https://gateway.example.test/v1/messages".freeze
  GATEWAY_REFUSED = "Your gateway refused this key. Acorn sends it in the header named apikey. Check that your gateway accepts it there.".freeze
  GATEWAY_UNREACHABLE = "We couldn’t reach your gateway. Check the address and try again.".freeze
  GATEWAY_NOT_ONE = "That address answered, but it isn’t an AI gateway we can use. Check it and try again.".freeze
  GATEWAY_NO_MODEL = "None of our Claude models answered on this gateway. Check which Claude models it serves and try again.".freeze

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "an agent with its own key is handed that key at each model request, never the install's" do
    agent = create_user.agents.sole
    agent.update_column(:model, CLAUDE)
    assert_nil ask(agent, gateway: false, model: CLAUDE)["modelCredential"], "none of its own: the install's, as before"

    agent.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
    assert_equal({ "kind" => "anthropic_key", "key" => CLAUDE_KEY }, ask(agent, gateway: false, model: CLAUDE)["modelCredential"])
    assert_equal({ "kind" => "anthropic_key", "key" => CLAUDE_KEY }, ask(agent, gateway: false)["modelCredential"], "unnamed, its agent's model")
    assert_nil ask(agent, tool: true)["modelCredential"], "a tool's check is handed no key"
  end

  # A longer context would raise their bill, or run their plan down faster: the sidecar keeps their earlier limit (docs/agent.md).
  test "the sidecar is told when an agent's Claude calls run on its own plan, key or gateway, and only then" do
    agent = create_user.agents.sole
    agent.update_column(:model, CLAUDE)
    assert_not own_claude(agent), "the install's plan"

    agent.workspace.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => OPENAI_KEY })
    assert_not own_claude(agent), "their OpenAI key runs no Claude"

    gateway = { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test" }
    [ agent, agent.workspace, agent.user ].each do |owner|
      { "claude_sub" => { "key" => CLAUDE_SIGN_IN }, "anthropic_key" => { "key" => CLAUDE_KEY }, "gateway" => gateway }.each do |kind, secret|
        own = owner.credentials.create!(kind: kind, name: kind, secret: secret)
        assert own_claude(agent), "#{kind} of its #{owner.class.name.downcase}'s"
        own.destroy!
        assert_not own_claude(agent), "gone with it"
      end
    end
  end

  test "an agent on another model whose helpers may run on Claude through its own key says so too" do
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { signedIn: [ "anthropic" ], models: [ { id: "anthropic/claude-sonnet-5-5", name: "Claude Sonnet 5.5", thinkingLevels: %w[ high ] } ] }.to_json)
    agent = create_user.agents.sole
    agent.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
    agent.update_columns(model: "openai-codex/gpt-6.2-sol", capabilities: [ "subagents" ])
    assert own_claude(agent)
    agent.update_columns(capabilities: [])
    assert_not own_claude(agent), "no helpers, no Claude calls"
  end

  test "a key the sidecar can't run the model on stops the turn, saying so" do
    assert_equal "Stopped: this workspace’s own sign-in or key can’t run this model. Choose another model, or change the key on the workspace’s Models page.",
      Conversation::Failure.sentence("own_credential_unusable")
  end

  test "a key that doesn't suit the request's model is not handed over" do
    agent = create_user.agents.sole
    agent.workspace.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => OPENAI_KEY })

    assert_nil ask(agent, gateway: false, model: CLAUDE)["modelCredential"]
    assert_equal({ "kind" => "openai_key", "key" => OPENAI_KEY }, ask(agent, gateway: false, model: "openai/gpt-5.5")["modelCredential"])
  end

  test "a workspace's owner adds and removes its key on its Models page, which shows only the key's end" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in

    get subscriptions_path
    assert_response :redirect, "an owner who is no admin goes to their own Models page"
    get workspace_credentials_path(workspace)
    assert_response :success
    assert_select "form[action=?] input[type=password][name='credential[secret]']", workspace_credentials_path(workspace)

    post workspace_credentials_path(workspace), params: { credential: { kind: "anthropic_key", secret: " #{CLAUDE_KEY} ", base_url: "https://gateway.example.test" } }
    assert_redirected_to workspace_credentials_path(workspace)
    assert_equal "Saved. Your Claude API key now runs Claude models for your office, from the next message. An assistant with its own Claude plan, key or gateway keeps that.", flash[:notice]
    credential = workspace.credentials.sole
    assert_equal [ "anthropic_key", "Claude API key", CLAUDE_KEY ], [ credential.kind, credential.name, credential.secret["key"] ]
    assert_equal({ "key" => CLAUDE_KEY }, credential.secret, "an address is sealed only for a gateway")
    follow_redirect!
    assert_select "#credentials", /Claude API key.*ends in wxyz/m
    assert_not_includes response.body, CLAUDE_KEY

    post workspace_credentials_path(workspace), params: { credential: { kind: "openai_key", secret: CLAUDE_KEY } }
    assert_response :unprocessable_entity
    assert_not_includes response.body, CLAUDE_KEY, "a refused key is not shown back"

    delete workspace_credential_path(workspace, credential)
    assert_redirected_to workspace_credentials_path(workspace)
    assert_empty workspace.credentials
  end

  test "the Models page offers only Claude kinds and a gateway until a real OpenAI call is proven; an OpenAI key posted anyway is refused" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in

    get workspace_credentials_path(workspace)
    assert_select "select[name='credential[kind]'] option", count: 3
    assert_select "select[name='credential[kind]'] option[value=openai_key]", count: 0

    post workspace_credentials_path(workspace), params: { credential: { kind: "openai_key", secret: OPENAI_KEY } }
    assert_response :unprocessable_entity
    assert_empty workspace.credentials
  end

  test "a workspace's owner pastes a gateway's address and key once; each model request is then handed both, and the page shows neither" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    owner = User.find_by!(oidc_sub: "owner") # tenancy-ok: the person this test signed in
    workspace = owner.owned_workspaces.sole
    agent = owner.agents.first
    agent.update_column(:model, CLAUDE)

    get workspace_credentials_path(workspace)
    assert_select "select[name='credential[kind]'] option[value=gateway]", text: "Gateway"
    # The page never says "AI gateway".
    assert_select "p.muted", text: "Connect your own Claude plan, key or gateway. Your assistants switch to it from their next message."
    assert_select "#credential_base_url_hint", text: "Your gateway’s address, starting https://. Your assistants send each message through it, with the key below."
    assert_not_includes response.body, "AI gateway"
    assert_select "form[action=?] input[type=text][name='credential[base_url]']", workspace_credentials_path(workspace)

    answering_gateway { post workspace_credentials_path(workspace), params: { credential: { kind: "gateway", base_url: " https://gateway.example.test ", secret: " #{GATEWAY_KEY} " } } }
    assert_redirected_to workspace_credentials_path(workspace)
    credential = workspace.credentials.sole
    assert_equal [ "gateway", "Gateway", GATEWAY_KEY, "https://gateway.example.test" ], [ credential.kind, credential.name, credential.key, credential.base_url ]
    assert_equal "Saved. Your assistants now run on Claude Opus 5.5 through your gateway, from the next message.", flash[:notice]
    assert workspace.reload.gateway_only?
    assert_equal "own-gateway/bedrock/claude-opus-5-5", agent.reload.model
    follow_redirect!
    assert_select "#credentials", /Gateway.*ends in 4321/m
    assert_select "#credentials [data-turbo-confirm=?]", "Remove your gateway? Your assistants stop using it from their next message."
    assert_not_includes response.body, GATEWAY_KEY

    assert_equal({ "kind" => "gateway", "key" => GATEWAY_KEY, "baseUrl" => "https://gateway.example.test" },
      ask(agent, gateway: false, model: agent.model)["modelCredential"])

    post workspace_credentials_path(workspace), params: { credential: { kind: "gateway", base_url: "http://web:3000", secret: GATEWAY_KEY } }
    assert_response :unprocessable_entity
    assert_select ".field__error", text: "That doesn’t look like a gateway address. It starts with https:// and names the gateway."
    assert_equal "https://gateway.example.test", credential.reload.base_url, "a refused address replaces nothing"

    delete workspace_credential_path(workspace, credential)
    assert_equal "Removed your gateway. Your assistants now run on Acorn’s AI again, from the next message.", flash[:notice]
    assert_not workspace.reload.gateway_only?
    assert_equal CLAUDE, agent.reload.model
  end

  # Saving a kind replaces its row, so the one saved last
  # runs a model that more than one suits, even re-saved with the same key.
  test "the kind saved last runs a Claude model: a Claude plan saved again after a gateway runs it again, with a new key or the same one" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    owner = User.find_by!(oidc_sub: "owner") # tenancy-ok: the person this test signed in
    workspace = owner.owned_workspaces.sole
    agent = owner.agents.first
    save = ->(kind, key) do
      answering_gateway { post workspace_credentials_path(workspace), params: { credential: { kind:, secret: key, base_url: "https://gateway.example.test" } } }
      assert_redirected_to workspace_credentials_path(workspace)
      agent.thinking_credential_for(CLAUDE)
    end

    assert_equal "claude_sub", save.("claude_sub", CLAUDE_SIGN_IN).kind
    assert_equal "gateway", save.("gateway", GATEWAY_KEY).kind, "the gateway, saved last"
    newer = "sk-ant-oat01-made-up-for-tests-only-new1"
    assert_equal [ "claude_sub", newer ], save.("claude_sub", newer).then { [ it.kind, it.key ] }, "a new key"
    assert_equal "gateway", save.("gateway", GATEWAY_KEY).kind
    assert_equal [ "claude_sub", newer ], save.("claude_sub", newer).then { [ it.kind, it.key ] }, "the same key again"
    assert_equal 1, workspace.credentials.where(kind: "claude_sub").count, "one of each kind"
    assert_equal 1, workspace.credentials.where(kind: "gateway").count
  end

  test "a refused key saved over an old one leaves the old one as it was" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    owner = User.find_by!(oidc_sub: "owner") # tenancy-ok: the person this test signed in
    workspace = owner.owned_workspaces.sole
    agent = owner.agents.first
    post workspace_credentials_path(workspace), params: { credential: { kind: "claude_sub", secret: CLAUDE_SIGN_IN } }
    old = workspace.credentials.sole

    post workspace_credentials_path(workspace), params: { credential: { kind: "claude_sub", secret: CLAUDE_KEY } }
    assert_response :unprocessable_entity
    assert_select ".field__error", text: "That doesn’t look like a Claude token. It starts with sk-ant-oat."
    assert_equal [ old.id, CLAUDE_SIGN_IN ], [ workspace.credentials.sole.id, workspace.credentials.sole.key ]
    assert_equal old, agent.thinking_credential_for(CLAUDE)
  end

  test "a gateway saved as \"AI gateway\" before is called \"Gateway\" on its row and \"gateway\" mid-sentence: in its Remove dialog and its flashes" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    owner = User.find_by!(oidc_sub: "owner") # tenancy-ok: the person this test signed in
    workspace = owner.owned_workspaces.sole
    agent = owner.agents.first
    old = workspace.credentials.create!(kind: "gateway", name: "AI gateway", secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test" })

    get workspace_credentials_path(workspace)
    assert_select "#credentials .ui-row__label", /\AGateway\s+ends in 4321\s+In use for the Claude models it serves\z/
    assert_not_includes response.body, "AI gateway"
    assert_select "#credentials [data-turbo-confirm=?]", "Remove your gateway? Your assistants stop using it from their next message."
    delete workspace_credential_path(workspace, old)
    assert_equal "Removed your gateway. Your assistants now run on Acorn’s AI again, from the next message.", flash[:notice]

    agent.credentials.create!(kind: "gateway", name: "AI gateway", secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test" })
    get agent_credentials_path(agent)
    assert_select "#credentials .ui-row__label", /\AGateway\s+ends in 4321\s+In use for the Claude models it serves\z/
    assert_not_includes response.body, "AI gateway"
    assert_select "#credentials [data-turbo-confirm=?]", "Remove your gateway? #{agent.name} stops using it from the next message."
    answering_gateway { post agent_credentials_path(agent), params: gateway_params }
    assert_equal "Saved. #{agent.name} now runs on Claude Opus 5.6 through your gateway, from the next message.", flash[:notice]
  end

  test "every kind has its label from the kind, whatever name was stored" do
    assert_equal({ "claude_sub" => "Claude sign-in", "anthropic_key" => "Claude API key", "chatgpt_sub" => "ChatGPT sign-in",
      "openai_key" => "OpenAI API key", "gateway" => "Gateway" }, Credential::KINDS.keys.index_with { Credential.new(kind: it, name: "AI gateway").label })
  end

  test "every kind has its words for the middle of a sentence, a gateway's lowercase" do
    assert_equal({ "claude_sub" => "Claude plan", "anthropic_key" => "Claude API key", "chatgpt_sub" => "ChatGPT plan",
      "openai_key" => "OpenAI API key", "gateway" => "gateway" }, Credential::KINDS.keys.index_with { Credential.new(kind: it).phrase })
  end

  test "every kind the Models page offers has its save flash in the approved words, for the office and for one assistant" do
    agent = Agent.new(name: "Juniper")
    assert_equal({
      "claude_sub" => [ "Saved. Your Claude plan now runs Claude models for your office, from the next message. An assistant with its own Claude plan, key or gateway keeps that.",
        "Saved. Juniper uses your Claude plan for Claude models from the next message." ],
      "anthropic_key" => [ "Saved. Your Claude API key now runs Claude models for your office, from the next message. An assistant with its own Claude plan, key or gateway keeps that.",
        "Saved. Juniper uses your Claude API key for Claude models from the next message." ],
      "gateway" => [ "Saved. Your gateway now runs the Claude models it serves for your office, from the next message. An assistant with its own Claude plan, key or gateway keeps that.",
        "Saved. Juniper uses your gateway for the Claude models it serves from the next message." ]
    }, Workspaces::CredentialsController::OFFERED.index_with { [ Credential.new(kind: it).saved, Credential.new(kind: it).saved_for(agent) ] })
  end

  test "a token or key of the wrong shape for its kind is refused in the approved words, saying what it starts with" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in

    post workspace_credentials_path(workspace), params: { credential: { kind: "claude_sub", secret: CLAUDE_KEY } }
    assert_response :unprocessable_entity
    assert_select ".field__error", text: "That doesn’t look like a Claude token. It starts with sk-ant-oat."

    post workspace_credentials_path(workspace), params: { credential: { kind: "anthropic_key", secret: OPENAI_KEY } }
    assert_response :unprocessable_entity
    assert_select ".field__error", text: "That doesn’t look like a Claude API key. It starts with sk-ant-."
    assert_empty workspace.credentials
  end

  test "a wrong-prefix error keeps the prefix on one line, as plain text people can copy" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in

    post workspace_credentials_path(workspace), params: { credential: { kind: "claude_sub", secret: CLAUDE_KEY } }
    assert_select ".field__error .nowrap", text: "sk-ant-oat."
    post workspace_credentials_path(workspace), params: { credential: { kind: "anthropic_key", secret: OPENAI_KEY } }
    assert_select ".field__error .nowrap", text: "sk-ant-."
    assert_no_match(/\u2011/, response.body, "no non-breaking hyphen")
  end

  test "a member who doesn't own the workspace can neither see nor add nor remove its keys" do
    owner = create_user(name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: owner)
    credential = workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
    sign_in_via_ajent(subject: "member", email: "member@example.com", name: "Member")
    workspace.memberships.create!(user: User.find_by!(oidc_sub: "member"), role: "member") # tenancy-ok: the person this test signed in

    get workspace_credentials_path(workspace)
    assert_response :not_found
    post workspace_credentials_path(workspace), params: { credential: { kind: "anthropic_key", secret: CLAUDE_KEY } }
    assert_response :not_found
    delete workspace_credential_path(workspace, credential)
    assert_response :not_found
    assert_equal [ credential ], workspace.credentials.reload
  end

  test "on the Models page only Models is open in the sidebar, and Workspaces is open on its own page" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = User.find_by!(oidc_sub: "owner").owned_workspaces.sole # tenancy-ok: the person this test signed in

    get workspace_credentials_path(workspace)
    assert_select ".settings-nav__link[aria-current=page]", 1
    assert_select ".settings-nav__link[aria-current=page][href=?]", workspace_credentials_path(workspace), text: "Models"

    get workspace_usage_path(workspace)
    assert_select ".settings-nav__link[aria-current=page]", 1
    assert_select ".settings-nav__link[aria-current=page][href=?]", workspace_usage_path(workspace), text: "Usage"

    get workspaces_path
    assert_select ".settings-nav__link[aria-current=page]", 1
    assert_select ".settings-nav__link[aria-current=page][href=?]", workspaces_path, text: "Workspaces"
  end

  test "a workspace's owner adds a key for one agent alone on its Models page, which it uses before the workspace's" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    owner = User.find_by!(oidc_sub: "owner") # tenancy-ok: the person this test signed in
    agent = owner.agents.first
    agent.update_column(:model, CLAUDE)
    other = owner.start_agent("Second", workspace: agent.workspace)
    agent.workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => "sk-ant-api03-the-workspaces-own-key-1111" })

    get agent_path(agent)
    assert_select "a[href=?]", agent_credentials_path(agent), text: "Models"
    get agent_credentials_path(agent)
    assert_response :success
    assert_select "p.muted", text: "Connect a Claude plan, an API key or a gateway for #{agent.name} alone. #{agent.name} uses it before your office’s, from the next message."
    assert_select "#credentials", /None yet/
    assert_select "form[action=?] input[type=password][name='credential[secret]']", agent_credentials_path(agent)

    post agent_credentials_path(agent), params: { credential: { kind: "anthropic_key", secret: CLAUDE_KEY } }
    assert_redirected_to agent_credentials_path(agent)
    assert_equal "Saved. #{agent.name} uses your Claude API key for Claude models from the next message.", flash[:notice]
    assert_equal CLAUDE_KEY, agent.credentials.sole.key
    follow_redirect!
    assert_select "#credentials", /Claude API key.*ends in wxyz/m
    assert_not_includes response.body, CLAUDE_KEY
    assert_equal CLAUDE_KEY, ask(agent, gateway: false, model: CLAUDE).dig("modelCredential", "key"), "its own, before the workspace's"
    assert_equal "sk-ant-api03-the-workspaces-own-key-1111", ask(other, gateway: false, model: CLAUDE).dig("modelCredential", "key"), "another agent keeps the workspace's"

    delete agent_credential_path(agent, agent.credentials.sole)
    assert_redirected_to agent_credentials_path(agent)
    assert_empty agent.credentials
  end

  test "a member who doesn't own the workspace can neither see nor add nor remove an agent's keys" do
    owner = create_user(name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: owner)
    agent = owner.start_agent("Pilot helper", workspace: workspace)
    credential = agent.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
    sign_in_via_ajent(subject: "member", email: "member@example.com", name: "Member")
    workspace.memberships.create!(user: User.find_by!(oidc_sub: "member"), role: "member") # tenancy-ok: the person this test signed in

    get agent_path(agent)
    assert_select "a[href=?]", agent_credentials_path(agent), count: 0
    get agent_credentials_path(agent)
    assert_response :not_found
    post agent_credentials_path(agent), params: { credential: { kind: "anthropic_key", secret: CLAUDE_KEY } }
    assert_response :not_found
    delete agent_credential_path(agent, credential)
    assert_response :not_found
    assert_equal [ credential ], agent.credentials.reload
  end

  test "saving a gateway fetches its models, Refresh models updates them, and failures fall back with a loud log" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    owner = User.find_by!(oidc_sub: "owner") # tenancy-ok: the person this test signed in
    workspace = owner.owned_workspaces.sole
    agent = owner.agents.first
    agent.update_column(:model, CLAUDE)

    previous_resolver = McpServer::Address.resolver
    McpServer::Address.resolver = ->(_host) { [ "93.184.216.34" ] }
    begin
      first = stub_request(:get, "https://gateway.example.test/v1/models")
        .with(headers: { "Apikey" => GATEWAY_KEY })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
          body: { data: [ { id: "custom/claude-opus-5-5" }, { id: "bedrock/claude-sonnet-5-5" } ] }.to_json)
      gateway_answers(200)

      post workspace_credentials_path(workspace), params: gateway_params
      assert_redirected_to workspace_credentials_path(workspace)
      credential = workspace.credentials.sole
      assert_equal %w[ custom/claude-opus-5-5 bedrock/claude-sonnet-5-5 ], credential.gateway_model_ids
      assert_equal "own-gateway/custom/claude-opus-5-5", agent.reload.model
      follow_redirect!
      assert_select "#credentials form[action=?] button", refresh_workspace_credential_path(workspace, credential), text: "Refresh models"
      assert_equal({ "kind" => "gateway", "key" => GATEWAY_KEY, "baseUrl" => "https://gateway.example.test", "model" => "custom/claude-opus-5-5" },
        ask(agent, gateway: false, model: agent.model)["modelCredential"])

      # Saving a gateway surfaces its fetched models in both model pickers and lets an agent select one.
      get agent_path(agent)
      assert_response :success
      assert_select "#agent_model option[value=?]", "own-gateway/custom/claude-opus-5-5", count: 1
      assert_select "#agent_model option[value=?]", "own-gateway/bedrock/claude-sonnet-5-5", count: 1
      get conversation_path(agent.conversation)
      assert_response :success
      assert_select "#command_menu [data-command=model][data-name=?]", "own-gateway/custom/claude-opus-5-5", count: 1

      patch agent_path(agent), params: { agent: { model: "own-gateway/custom/claude-opus-5-5" } }
      assert_redirected_to agent_path(agent)
      assert_equal "own-gateway/custom/claude-opus-5-5", agent.reload.model
      assert_equal({ "kind" => "gateway", "key" => GATEWAY_KEY, "baseUrl" => "https://gateway.example.test", "model" => "custom/claude-opus-5-5" },
        ask(agent, gateway: false, model: "own-gateway/custom/claude-opus-5-5")["modelCredential"])

      remove_request_stub(first)
      second = stub_request(:get, "https://gateway.example.test/v1/models")
        .with(headers: { "Apikey" => GATEWAY_KEY })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
          body: { data: [ { id: "bedrock/claude-haiku-5-5" } ] }.to_json)

      post refresh_workspace_credential_path(workspace, credential)
      assert_redirected_to workspace_credentials_path(workspace)
      assert_equal "Refreshed models from your gateway.", flash[:notice]
      assert_equal %w[ custom/claude-opus-5-5 bedrock/claude-haiku-5-5 ], credential.reload.gateway_model_ids

      remove_request_stub(second)
      stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 500, body: "error")
      post refresh_workspace_credential_path(workspace, credential)
      assert_redirected_to workspace_credentials_path(workspace)
      assert_equal [ "custom/claude-opus-5-5", *Credential::GATEWAY_MODELS.keys ], credential.reload.gateway_model_ids
    ensure
      McpServer::Address.resolver = previous_resolver
    end
  end

  # Claude 5.6 became the default (21 Dec) before any gateway was known to serve it: a new agent there would have
  # thought on the install's plan, its workspace's gateway unused.
  test "a new agent with no model chosen starts on one its workspace's gateway lists, never the default on the install's plan" do
    # The default itself where the gateway lists it, wherever it stands in the list, else the fixed 5.5 route.
    { %w[ custom/claude-opus-4-6 bedrock/claude-opus-5-5 custom/claude-opus-5-6 ] => "own-gateway/custom/claude-opus-5-6",
      %w[ custom/claude-opus-4-6 bedrock/claude-opus-5-5 ] => "own-gateway/bedrock/claude-opus-5-5" }.each_with_index do |(models, expected), i|
      owner, workspace = gateway_office("Owner #{i}", models: models)

      defaulting_to_opus_5_6 { assert_equal expected, owner.start_agent("Second", workspace: workspace).reload.model }
    end
  end

  # Saved before a gateway's list was fetched at all (#1654), and not refreshed since: nothing stored but its key and address.
  test "a new agent starts on one of the fixed routes where the gateway has no stored list, and the gateway pays" do
    owner, workspace = gateway_office
    assert_equal %w[ key base_url ], workspace.credentials.sole.secret.keys

    defaulting_to_opus_5_6 do
      made = owner.start_agent("Second", workspace: workspace)
      assert_includes Credential::GATEWAY_MODELS.keys.map { "own-gateway/#{it}" }, made.model
      assert_equal "own-gateway/bedrock/claude-opus-5-5", made.model, "the Opus of the three"
    end
  end

  # Rails' half of the turn: the model the sidecar is told, and the address and key it is handed for that model. That
  # the request then goes to that address, never the install's, is the sidecar's (agent/test/own-credentials.test.mjs).
  test "a new agent's first turn is sent to the sidecar on the gateway's model, with the gateway's address and key" do
    owner, workspace = gateway_office
    turns = "#{SIDECAR}/v1/conversations/12/submissions"
    stub_request(:post, turns).to_return(status: 202, body: { id: 31, status: "placed" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil }.to_json)

    defaulting_to_opus_5_6 do
      made = owner.start_agent("Second", workspace: workspace)
      create_conversation(made).submit("Plan my week", request_id: "first")

      assert_requested(:post, turns, times: 1) { JSON.parse(it.body).dig("definition", "model") == "own-gateway/bedrock/claude-opus-5-5" }
      assert_equal({ "kind" => "gateway", "key" => GATEWAY_KEY, "baseUrl" => "https://gateway.example.test" },
        ask(made, gateway: false, model: "own-gateway/bedrock/claude-opus-5-5")["modelCredential"])
    end
  end

  test "a new agent starts on the gateway's first Claude model by name where it lists neither the default nor a fixed route for it" do
    owner, workspace = gateway_office(models: %w[ a-text-embedding custom/claude-opus-4-6 bedrock/claude-sonnet-5-5 ])

    defaulting_to_opus_5_6 { assert_equal "own-gateway/bedrock/claude-sonnet-5-5", owner.start_agent("Second", workspace: workspace).model }
  end

  test "a new agent keeps the default where the workspace has its own Claude plan beside its gateway, or no gateway" do
    owner, workspace = gateway_office

    defaulting_to_opus_5_6 do
      assert_equal OPUS_5_6, owner.start_agent("Elsewhere", workspace: Workspace.make(name: "No gateway", owner: owner)).model

      workspace.credentials.create!(kind: "claude_sub", name: "Claude", secret: { "key" => CLAUDE_SIGN_IN })
      assert_equal OPUS_5_6, owner.start_agent("Second", workspace: workspace).model
    end
  end

  test "the New agent form names the gateway model it will start on" do
    owner, workspace = gateway_office
    defaulting_to_opus_5_6 do
      owner.agents.sole.tap { |agent| agent.update_column(:model, OPUS_5_6) }.conversation.update!(last_message_at: Time.current)
      sign_in_via_ajent(subject: owner.oidc_sub, email: owner.email, name: owner.name)

      get new_agent_path(workspace_id: workspace.id)

      assert_select ".field__hint", /Uses Claude Opus 5\.5 \(Gateway\)\. Change it later/
    end
  end

  test "refresh refuses non-owners and non-gateway credentials" do
    owner = create_user(name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: owner)
    claude = workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
    gateway = workspace.credentials.create!(kind: "gateway", name: "Gateway", secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test" })

    sign_in_via_ajent(subject: "member", email: "member@example.com", name: "Member")
    workspace.memberships.create!(user: User.find_by!(oidc_sub: "member"), role: "member") # tenancy-ok: the person this test signed in
    post refresh_workspace_credential_path(workspace, gateway)
    assert_response :not_found

    sign_in_via_ajent(subject: owner.oidc_sub, email: owner.email, name: owner.name)
    post refresh_workspace_credential_path(workspace, claude)
    assert_response :not_found
  end

  # A gateway is asked with the key before it replaces anything, and only its
  # answer to an empty message decides. Its list of models gives their names alone.
  test "a gateway that refuses the key, can't be reached, or isn't one saves nothing, in words that say which" do
    workspace, _agent = signed_in_office
    [ [ -> { gateway_answers(401) }, GATEWAY_REFUSED ],
      [ -> { gateway_answers(403) }, GATEWAY_REFUSED ],
      [ -> { stub_request(:post, MESSAGES).to_timeout }, GATEWAY_UNREACHABLE ],
      [ -> { stub_request(:post, MESSAGES).to_raise(OpenSSL::SSL::SSLError) }, GATEWAY_UNREACHABLE ],
      [ -> { stub_request(:post, MESSAGES).to_raise(Errno::ECONNREFUSED) }, GATEWAY_UNREACHABLE ],
      [ -> { gateway_answers(502, body: "down") }, GATEWAY_UNREACHABLE ],
      [ -> { gateway_answers(400) }, GATEWAY_NOT_ONE ],
      [ -> { gateway_answers(503, body: { error: "unknown model" }.to_json) }, GATEWAY_NO_MODEL ],
      [ -> { gateway_answers(301, headers: { "Location" => "https://other.example.test/" }, body: "") }, GATEWAY_NOT_ONE ],
      [ -> { gateway_answers(200, headers: { "Content-Type" => "text/html" }, body: "<html>Sign in</html>") }, GATEWAY_NOT_ONE ],
      [ -> { gateway_answers(200, headers: { "Content-Type" => "text/plain" }, body: "ok") }, GATEWAY_NOT_ONE ] ].each do |answer, words|
      gateway_lists(404)
      answer.call
      on_public_address { post workspace_credentials_path(workspace), params: gateway_params }

      assert_response :unprocessable_entity
      assert_select ".field__error", text: words
      assert_not_includes response.body, GATEWAY_KEY
    end
    assert_not_requested :get, "https://other.example.test/"

    [ ->(_host) { raise SocketError, "getaddrinfo: Name or service not known" }, ->(_host) { [ "10.0.0.9" ] }, ->(_host) { [ "127.0.0.1" ] } ].each do |resolver|
      on_public_address(resolver) { post workspace_credentials_path(workspace), params: gateway_params }

      assert_response :unprocessable_entity
      assert_select ".field__error", text: GATEWAY_UNREACHABLE
    end
    assert_empty workspace.credentials
  end

  test "a new key the gateway won't take leaves the saved gateway as it was, still running, and says so" do
    workspace, agent = signed_in_office
    answering_gateway { post workspace_credentials_path(workspace), params: gateway_params }
    saved = workspace.credentials.sole
    newer = "gw-made-up-newer-key-9876"

    [ [ -> { gateway_answers(401) }, GATEWAY_REFUSED ], [ -> { gateway_answers(502, body: "bad gateway") }, GATEWAY_UNREACHABLE ],
      [ -> { gateway_answers(200, headers: { "Content-Type" => "text/html" }, body: "<html></html>") }, GATEWAY_NOT_ONE ] ].each do |answer, words|
      answer.call
      on_public_address { post workspace_credentials_path(workspace), params: gateway_params(newer) }

      assert_response :unprocessable_entity
      assert_select ".field__error", text: "#{words} Your saved key hasn’t changed."
      assert_not_includes response.body, newer
      assert_equal [ saved.id, GATEWAY_KEY ], [ workspace.credentials.sole.id, workspace.credentials.sole.key ]
      assert_equal({ "kind" => "gateway", "key" => GATEWAY_KEY, "baseUrl" => "https://gateway.example.test" },
        ask(agent, gateway: false, model: agent.reload.model)["modelCredential"], "the saved key still runs")
    end
  end

  test "an assistant's own gateway is asked the same way, and a refused key is saved nowhere" do
    _workspace, agent = signed_in_office
    gateway_lists(404)
    gateway_answers(403)

    on_public_address { post agent_credentials_path(agent), params: gateway_params }

    assert_response :unprocessable_entity
    assert_select ".field__error", text: GATEWAY_REFUSED
    assert_empty agent.credentials
  end

  test "the list loads with the key, but the message is refused, so the key is" do
    workspace, _agent = signed_in_office
    gateway_lists(200, models: %w[ bedrock/claude-opus-5-5 ])
    gateway_answers(401)

    on_public_address { post workspace_credentials_path(workspace), params: gateway_params }

    assert_response :unprocessable_entity
    assert_select ".field__error", text: GATEWAY_REFUSED
    assert_empty workspace.credentials
  end

  test "the list is refused, but a real short message gets 200 JSON, so it is saved, switches the assistant and turns on gateway_only" do
    workspace, agent = signed_in_office
    gateway_lists(403)
    gateway_answers(200)

    on_public_address { post workspace_credentials_path(workspace), params: gateway_params }

    assert_redirected_to workspace_credentials_path(workspace)
    assert_equal "Saved. Your assistants now run on Claude Opus 5.5 through your gateway, from the next message.", flash[:notice]
    assert workspace.reload.gateway_only?
    assert_equal "own-gateway/bedrock/claude-opus-5-5", agent.reload.model
    assert_equal Credential::GATEWAY_MODELS.keys, workspace.credentials.sole.gateway_model_ids
    assert_not workspace.credentials.sole.gateway_models_fetched?
    assert_requested(:post, MESSAGES, times: 1) do |request|
      body = JSON.parse(request.body)
      body["model"] == "bedrock/claude-opus-5-5" && body["max_tokens"] == 1 &&
        body["output_config"] == { "effort" => "low" } &&
        body["tools"].is_a?(Array) && body["tools"].size == 1 &&
        body["messages"] == [ { "role" => "user", "content" => "hi" } ]
    end
  end

  test "a gateway that returns 400 before checking the key, or 404/503 on every model, saves nothing and switches nothing" do
    workspace, agent = signed_in_office
    agent.update_column(:model, OPUS_5_6)
    gateway_lists(404)

    gateway_answers(400)
    on_public_address { post workspace_credentials_path(workspace), params: gateway_params }
    assert_response :unprocessable_entity
    assert_select ".field__error", text: GATEWAY_NOT_ONE
    assert_empty workspace.credentials
    assert_not workspace.reload.gateway_only?
    assert_equal OPUS_5_6, agent.reload.model

    gateway_answers(404, body: { type: "error", error: { type: "not_found_error", message: "model not found" } }.to_json)
    on_public_address { post workspace_credentials_path(workspace), params: gateway_params }
    assert_response :unprocessable_entity
    assert_select ".field__error", text: GATEWAY_NO_MODEL
    assert_empty workspace.credentials
    assert_not workspace.reload.gateway_only?
    assert_equal OPUS_5_6, agent.reload.model
  end

  test "saving a gateway that doesn't serve Opus 5.6 switches existing and new assistants to Opus 5.5, confines the office to its gateway, and removing restores Opus 5.6" do
    workspace, agent = signed_in_office
    agent.update_column(:model, OPUS_5_6)
    gateway_lists(404)
    seen_models = []
    stub_request(:post, MESSAGES).to_return do |request|
      model = JSON.parse(request.body)["model"]
      seen_models << model
      if model == "bedrock/claude-opus-5-5"
        { status: 200, headers: { "Content-Type" => "application/json" }, body: { id: "msg_1", type: "message", model: model, content: [ { type: "text", text: "ok" } ] }.to_json }
      else
        { status: 503, headers: { "Content-Type" => "application/json" }, body: { error: "unknown model" }.to_json }
      end
    end

    on_public_address { post workspace_credentials_path(workspace), params: gateway_params }

    assert_redirected_to workspace_credentials_path(workspace)
    assert_equal %w[ bedrock/claude-opus-5-6 claude-opus-5-6 bedrock/claude-opus-5-5 ], seen_models
    assert_equal "Saved. Your assistants now run on Claude Opus 5.5 through your gateway, from the next message.", flash[:notice]
    assert workspace.reload.gateway_only?
    assert_equal "own-gateway/bedrock/claude-opus-5-5", agent.reload.model

    # New assistants in the office start directly on the verified gateway model.
    newer = workspace.owner.start_agent("Second", workspace: workspace)
    assert_equal "own-gateway/bedrock/claude-opus-5-5", newer.model

    # Picker and helpers offer ONLY own-gateway/* models.
    choices = ModelCatalog.choices(workspace: workspace).map(&:id)
    assert choices.any?
    assert choices.all? { it.start_with?("own-gateway/") }, choices.inspect
    assert ModelCatalog.for_helpers(workspace).pluck(:id).all? { it.start_with?("own-gateway/") }

    # Requests on own-gateway/* go out with the customer's gateway key; non-gateway models are refused (no silent fallback to ours).
    allowed = ask(agent, gateway: false, model: "own-gateway/bedrock/claude-opus-5-5")
    assert_equal true, allowed["allowed"]
    assert_equal({ "kind" => "gateway", "key" => GATEWAY_KEY, "baseUrl" => "https://gateway.example.test" }, allowed["modelCredential"])

    refused = ask(agent, gateway: false, model: OPUS_5_6)
    assert_equal false, refused["allowed"]
    assert_equal "gateway_only", refused["refused"]
    assert_nil refused["modelCredential"]
    assert_not agent.can_think?(OPUS_5_6)

    # Plain-language note for web search & phone calls (no "model", no internal names), and phone calls blocked.
    instructions = agent.definition([])[:instructions]
    assert_includes instructions, "web search and phone calls are turned off"
    assert_includes instructions, "uses its own AI gateway"
    assert_not Tool::PlaceCall.available_to?(agent)

    # /model works in a self-serve office with its own gateway (never says basic plan) and offers the gateway's models.
    workspace.update!(self_serve: true)
    assert_not agent.reload.basic_plan?
    patch agent_path(agent), params: { command: "model", agent: { model: "sonnet" } }
    assert_redirected_to agent_path(agent)
    assert_nil flash[:alert]
    assert_equal "own-gateway/bedrock/claude-sonnet-5-5", agent.reload.model
    workspace.update!(self_serve: false)

    # Assigning an assistant is refused while confined to an own gateway, and an own-gateway/* model never counts as basic_plan?.
    teammate = create_user(name: "Teammate", email: "teammate@example.com")
    workspace.update!(self_serve: true)
    assert_not agent.assign_to(teammate.email, by: workspace.owner)
    assert_includes agent.errors.full_messages.to_sentence, "can’t be assigned while this office uses its own AI gateway"
    other_self_serve = Workspace.make(name: "Other", owner: teammate)
    other_self_serve.update!(self_serve: true)
    stranded = Agent.new(workspace: other_self_serve, user: teammate, name: "Stranded", model: "own-gateway/bedrock/claude-opus-5-5")
    assert_not stranded.basic_plan?
    assert_not stranded.can_think?
    workspace.update!(self_serve: false)

    # Removing the gateway turns off gateway_only and restores assistants to what they had before.
    delete workspace_credential_path(workspace, workspace.credentials.sole)
    assert_redirected_to workspace_credentials_path(workspace)
    assert_equal "Removed your gateway. Your assistants now run on Acorn’s AI again, from the next message.", flash[:notice]
    assert_not workspace.reload.gateway_only?
    assert_equal OPUS_5_6, agent.reload.model
  end

  test "an office that already had a gateway with gateway_only off is left unchanged" do
    _owner, workspace = gateway_office
    assert_not workspace.gateway_only?
    assert_not AiGateway.own_gateway_only?(workspace)
  end

  test "saving then removing a gateway on an admin-confined office keeps gateway_only on and never falls back to Acorn's AI" do
    workspace, agent = signed_in_office
    workspace.update!(gateway_only: true)
    assert AiGateway.install_client?(workspace)

    answering_gateway { post workspace_credentials_path(workspace), params: gateway_params }
    assert_redirected_to workspace_credentials_path(workspace)
    credential = workspace.credentials.sole
    assert_not credential.enabled_gateway_only?
    assert workspace.reload.gateway_only?
    assert AiGateway.own_gateway_only?(workspace)

    delete workspace_credential_path(workspace, credential)
    assert_redirected_to workspace_credentials_path(workspace)
    assert_equal "Removed your gateway. This office stays on gateway models only.", flash[:notice]
    assert workspace.reload.gateway_only?
    assert AiGateway.install_client?(workspace)
    assert AiGateway.confined?(workspace)
    refused = ask(agent.reload, gateway: false, model: OPUS_5_6)
    assert_equal false, refused["allowed"]
    assert_equal "gateway_only", refused["refused"]
  end

  test "an admin confining an office that already confined itself keeps gateway_only on when the owner removes the gateway" do
    workspace, agent = signed_in_office

    answering_gateway { post workspace_credentials_path(workspace), params: gateway_params }
    assert_redirected_to workspace_credentials_path(workspace)
    credential = workspace.credentials.sole
    assert credential.enabled_gateway_only?
    assert workspace.reload.gateway_only?

    with_setting(:access, :admins, %w[ owner@example.com ]) do
      post subscriptions_gateway_workspaces_path, params: { workspace_id: workspace.id }
      assert_redirected_to subscriptions_path
    end
    assert_not credential.reload.enabled_gateway_only?
    assert workspace.reload.gateway_only?
    assert AiGateway.own_gateway_only?(workspace)
    assert_not AiGateway.own_gateway_enabled_only?(workspace)

    delete workspace_credential_path(workspace, credential)
    assert_redirected_to workspace_credentials_path(workspace)
    assert_equal "Removed your gateway. This office stays on gateway models only.", flash[:notice]
    assert workspace.reload.gateway_only?
    assert AiGateway.install_client?(workspace)
    assert AiGateway.confined?(workspace)
    refused = ask(agent.reload, gateway: false, model: OPUS_5_6)
    assert_equal false, refused["allowed"]
    assert_equal "gateway_only", refused["refused"]
  end

  test "saving a gateway in a GATEWAY__WORKSPACE_IDS office is refused cleanly in words" do
    workspace, _agent = signed_in_office
    with_setting(:gateway, :workspace_ids, [ workspace.id.to_s ]) do
      on_public_address { post workspace_credentials_path(workspace), params: gateway_params }
      assert_response :unprocessable_entity
      assert_select ".field__error", text: /install’s AI gateway/
      assert_empty workspace.credentials
    end
  end

  test "neither the page nor the log shows the key, whatever the gateway answers" do
    workspace, _agent = signed_in_office
    gateway_lists(401, body: { error: "unknown key #{GATEWAY_KEY}" }.to_json)
    log = +""

    [ [ 401, { "Content-Type" => "application/json" }, { error: "unknown key #{GATEWAY_KEY}" }.to_json ],
      [ 200, { "Content-Type" => "text/html" }, "<p>#{GATEWAY_KEY}</p>" ], [ 503, {}, GATEWAY_KEY ],
      [ 400, { "Content-Type" => "application/json" }, { error: "bad request #{GATEWAY_KEY}" }.to_json ] ].each do |status, headers, body|
      gateway_answers(status, headers:, body:)
      log << capture_log { on_public_address { post workspace_credentials_path(workspace), params: gateway_params } }
      assert_not_includes response.body, GATEWAY_KEY, status.to_s
      assert_not_includes flash.to_h.values.join, GATEWAY_KEY
    end
    log << capture_log { on_public_address(->(_host) { [ "10.0.0.9" ] }) { post workspace_credentials_path(workspace), params: gateway_params } }

    assert_match(/Gateway key check refused: HTTP 401/, log)
    assert_not_includes log, GATEWAY_KEY
  end

  test "a gateway address with a path prefix, /v1 or /v1/messages saves after checking {prefix}/v1/messages and hands its address to the sidecar" do
    workspace, agent = signed_in_office
    stub_request(:get, "https://gateway.example.test/team/claude/v1/models")
      .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { error: "not found" }.to_json)
    stub_request(:post, "https://gateway.example.test/team/claude/v1/messages")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { id: "msg_1", type: "message", model: "bedrock/claude-opus-5-5", content: [ { type: "text", text: "ok" } ] }.to_json)

    on_public_address do
      post workspace_credentials_path(workspace),
        params: { credential: { kind: "gateway", base_url: "https://gateway.example.test/team/claude/v1/messages", secret: GATEWAY_KEY } }
    end

    assert_redirected_to workspace_credentials_path(workspace)
    assert_requested :post, "https://gateway.example.test/team/claude/v1/messages", times: 1
    assert_equal "https://gateway.example.test/team/claude/v1/messages", ask(agent, gateway: false, model: agent.reload.model).dig("modelCredential", "baseUrl")
  end

  private
    def signed_in_office
      sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
      owner = User.find_by!(oidc_sub: "owner") # tenancy-ok: the person this test signed in
      agent = owner.agents.first
      agent.update_column(:model, CLAUDE)
      [ owner.owned_workspaces.sole, agent ]
    end

    def gateway_params(key = GATEWAY_KEY) = { credential: { kind: "gateway", base_url: "https://gateway.example.test", secret: key } }

    # A gateway at a public address that answers a short real message with 200 JSON, and lists no models.
    def answering_gateway(&)
      gateway_lists(404)
      gateway_answers(200)
      on_public_address(&)
    end

    def gateway_lists(status, models: nil, body: nil)
      body ||= models ? { data: models.map { { id: it } } }.to_json : { error: "not found" }.to_json
      stub_request(:get, MODELS).to_return(status:, headers: { "Content-Type" => "application/json" }, body:)
    end

    def gateway_answers(status, headers: { "Content-Type" => "application/json" }, body: nil)
      body ||= status.between?(200, 299) ? { id: "msg_1", type: "message", model: "bedrock/claude-opus-5-5", content: [ { type: "text", text: "ok" } ] }.to_json : { type: "error" }.to_json
      stub_request(:post, MESSAGES).to_return(status:, headers:, body:)
    end

    def on_public_address(resolver = ->(_host) { [ "93.184.216.34" ] })
      previous = McpServer::Address.resolver
      McpServer::Address.resolver = resolver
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

    def own_claude(agent) = Agent.find(agent.id).definition([])[:ownClaude] # tenancy-ok: this test's own agent

    # An office with a gateway of its own, and its list where it has been fetched.
    def gateway_office(name = "Owner", models: nil)
      owner = create_user(name: name, email: "#{name.parameterize}@example.com")
      workspace = Workspace.make(name: "Office", owner: owner)
      workspace.credentials.create!(kind: "gateway", name: "Gateway",
        secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test", "models" => models }.compact)
      [ owner, workspace ]
    end

    def defaulting_to_opus_5_6(&)
      with_setting(:app, :default_model, nil) { with_setting(:pi_durable, :models, [ OPUS_5_6 ], &) }
    end

    def ask(agent, **grants)
      post "/agent/accesses", params: { actorId: agent.user_id.to_s, workspaceId: agent.id.to_s, **grants }, headers: rails_bearer, as: :json
      assert_response :ok
      response.parsed_body
    end
end
