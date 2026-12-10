require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A workspace's own model sign-in or key (Credential), added by its owner on
# its Models page, and handed to the sidecar at each model request in place of
# the install's (POST /agent/accesses, modelCredential). Every key is made up.
class OwnModelCredentialsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  CLAUDE_KEY = "sk-ant-api03-made-up-for-tests-only-wxyz".freeze
  OPENAI_KEY = "sk-proj-made-up-for-tests-only-0123".freeze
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

    post workspace_credentials_path(workspace), params: { credential: { kind: "anthropic_key", secret: " #{CLAUDE_KEY} " } }
    assert_redirected_to workspace_credentials_path(workspace)
    credential = workspace.credentials.sole
    assert_equal [ "anthropic_key", "Claude API key", CLAUDE_KEY ], [ credential.kind, credential.name, credential.secret["key"] ]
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

  test "the Models page offers only Claude kinds until a real OpenAI call is proven; an OpenAI key posted anyway is refused" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in

    get workspace_credentials_path(workspace)
    assert_select "select[name='credential[kind]'] option", count: 2
    assert_select "select[name='credential[kind]'] option[value=openai_key]", count: 0

    post workspace_credentials_path(workspace), params: { credential: { kind: "openai_key", secret: OPENAI_KEY } }
    assert_response :unprocessable_entity
    assert_empty workspace.credentials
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
    assert_select "#credentials", /None yet/
    assert_select "form[action=?] input[type=password][name='credential[secret]']", agent_credentials_path(agent)

    post agent_credentials_path(agent), params: { credential: { kind: "anthropic_key", secret: CLAUDE_KEY } }
    assert_redirected_to agent_credentials_path(agent)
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

  private
    def ask(agent, **grants)
      post "/agent/accesses", params: { actorId: agent.user_id.to_s, workspaceId: agent.id.to_s, **grants }, headers: rails_bearer, as: :json
      assert_response :ok
      response.parsed_body
    end
end
