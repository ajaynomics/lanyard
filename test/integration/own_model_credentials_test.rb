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

    post workspace_credentials_path(workspace), params: { credential: { kind: "gateway", base_url: " https://gateway.example.test ", secret: " #{GATEWAY_KEY} " } }
    assert_redirected_to workspace_credentials_path(workspace)
    credential = workspace.credentials.sole
    assert_equal [ "gateway", "Gateway", GATEWAY_KEY, "https://gateway.example.test" ], [ credential.kind, credential.name, credential.key, credential.base_url ]
    assert_equal "Saved. Your gateway now runs the Claude models it serves for your office, from the next message. An assistant with its own Claude plan, key or gateway keeps that.", flash[:notice]
    follow_redirect!
    assert_select "#credentials", /Gateway.*ends in 4321/m
    assert_select "#credentials [data-turbo-confirm=?]", "Remove your gateway? Your assistants stop using it from their next message."
    assert_not_includes response.body, GATEWAY_KEY

    assert_equal({ "kind" => "gateway", "key" => GATEWAY_KEY, "baseUrl" => "https://gateway.example.test" },
      ask(agent, gateway: false, model: CLAUDE)["modelCredential"])

    post workspace_credentials_path(workspace), params: { credential: { kind: "gateway", base_url: "http://web:3000", secret: GATEWAY_KEY } }
    assert_response :unprocessable_entity
    assert_select ".field__error", text: "That doesn’t look like a gateway address. It starts with https:// and names the gateway."
    assert_equal "https://gateway.example.test", credential.reload.base_url, "a refused address replaces nothing"

    delete workspace_credential_path(workspace, credential)
    assert_equal "Removed your gateway.", flash[:notice]
  end

  # Saving a kind replaces its row, so the one saved last
  # runs a model that more than one suits, even re-saved with the same key.
  test "the kind saved last runs a Claude model: a Claude plan saved again after a gateway runs it again, with a new key or the same one" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    owner = User.find_by!(oidc_sub: "owner") # tenancy-ok: the person this test signed in
    workspace = owner.owned_workspaces.sole
    agent = owner.agents.first
    save = ->(kind, key) do
      post workspace_credentials_path(workspace), params: { credential: { kind:, secret: key, base_url: "https://gateway.example.test" } }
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
    assert_equal "Removed your gateway.", flash[:notice]

    agent.credentials.create!(kind: "gateway", name: "AI gateway", secret: { "key" => GATEWAY_KEY, "base_url" => "https://gateway.example.test" })
    get agent_credentials_path(agent)
    assert_select "#credentials .ui-row__label", /\AGateway\s+ends in 4321\s+In use for the Claude models it serves\z/
    assert_not_includes response.body, "AI gateway"
    assert_select "#credentials [data-turbo-confirm=?]", "Remove your gateway? #{agent.name} stops using it from the next message."
    post agent_credentials_path(agent), params: { credential: { kind: "gateway", base_url: "https://gateway.example.test", secret: GATEWAY_KEY } }
    assert_equal "Saved. #{agent.name} uses your gateway for the Claude models it serves from the next message.", flash[:notice]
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

      post workspace_credentials_path(workspace), params: { credential: { kind: "gateway", base_url: "https://gateway.example.test", secret: GATEWAY_KEY } }
      assert_redirected_to workspace_credentials_path(workspace)
      credential = workspace.credentials.sole
      assert_equal %w[ custom/claude-opus-5-5 bedrock/claude-sonnet-5-5 ], credential.gateway_model_ids
      follow_redirect!
      assert_select "#credentials form[action=?] button", refresh_workspace_credential_path(workspace, credential), text: "Refresh models"
      assert_equal({ "kind" => "gateway", "key" => GATEWAY_KEY, "baseUrl" => "https://gateway.example.test", "model" => "custom/claude-opus-5-5" },
        ask(agent, gateway: false, model: CLAUDE)["modelCredential"])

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
      assert_equal %w[ bedrock/claude-haiku-5-5 ], credential.reload.gateway_model_ids

      remove_request_stub(second)
      stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 500, body: "error")
      post refresh_workspace_credential_path(workspace, credential)
      assert_redirected_to workspace_credentials_path(workspace)
      assert_equal Credential::GATEWAY_MODELS.keys, credential.reload.gateway_model_ids
    ensure
      McpServer::Address.resolver = previous_resolver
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

  private
    def ask(agent, **grants)
      post "/agent/accesses", params: { actorId: agent.user_id.to_s, workspaceId: agent.id.to_s, **grants }, headers: rails_bearer, as: :json
      assert_response :ok
      response.parsed_body
    end
end
