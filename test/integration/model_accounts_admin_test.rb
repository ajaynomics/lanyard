require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The model accounts are shared by every person's agents, so only an admin
# reaches them (ACCESS__ADMINS). To an ordinary user they do not exist, and
# nothing reaches the sidecar on their behalf.
class ModelAccountsAdminTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "an ordinary user can neither see nor change the model accounts, and is sent to their workspace's own instead" do
    sign_in_via_ajent(subject: "member", email: "member@example.com")

    get subscriptions_path
    assert_redirected_to workspace_credentials_path(User.find_by!(oidc_sub: "member").personal_workspace) # tenancy-ok: the person this test signed in
    delete subscription_path("anthropic"), params: { version: 1 }
    assert_response :not_found
    post subscription_login_path("anthropic"), params: { version: 1 }
    assert_response :not_found
    patch subscription_login_path("anthropic"), params: { login: { version: 1, id: "x", code: "y" } }
    assert_response :not_found
    patch subscription_key_path("anthropic-api"), params: { api_key: { version: 0, key: "sk-ant-api03-synthetic" } }
    assert_response :not_found
    delete subscription_key_path("anthropic-api"), params: { version: 1 }
    assert_response :not_found
    assert_not_requested :any, %r{\A#{Regexp.escape(SIDECAR)}/v1/subscriptions}
  end

  test "an ordinary user's agent page has no link to them; an admin's does" do
    sign_in_via_ajent(subject: "member", email: "member@example.com")
    agent = User.find_by!(oidc_sub: "member").agents.first # tenancy-ok: the person this test signed in
    agent.update_column(:model, "anthropic/claude-opus-5-5") # past the allowed list, which differs per install
    get agent_path(agent)
    assert_response :success
    assert_select "a[href=?]", subscriptions_path, count: 0

    with_setting(:access, :admins, %w[ member@example.com ]) do
      get agent_path(agent)
      assert_select "a[href=?]", subscriptions_path
    end
  end

  test "an ordinary user can neither lend the install's sign-in nor put a workspace on the gateway's models" do
    sign_in_via_ajent(subject: "member", email: "member@example.com")
    agent = User.find_by!(oidc_sub: "member").agents.first # tenancy-ok: the person this test signed in

    post subscriptions_lending_path, params: { lending: { workspace_id: agent.workspace_id } }
    assert_response :not_found
    post subscriptions_lending_path, params: { lending: { agent_id: agent.id } }
    assert_response :not_found
    post subscriptions_gateway_workspaces_path, params: { workspace_id: agent.workspace_id }
    assert_response :not_found
    assert_not agent.reload.install_sign_in?
    assert_not agent.workspace.reload.install_sign_in?
    assert_not agent.workspace.gateway_only?
  end

  test "an admin lends the install's sign-in to a workspace or one agent, and takes it back" do
    sign_in_via_ajent
    agent = create_user(name: "Owner").agents.sole

    post subscriptions_lending_path, params: { lending: { workspace_id: agent.workspace_id } }
    assert_redirected_to subscriptions_path
    assert agent.workspace.reload.install_sign_in?
    assert_not agent.reload.install_sign_in?
    delete subscriptions_lending_path, params: { lending: { workspace_id: agent.workspace_id } }
    assert_not agent.workspace.reload.install_sign_in?

    post subscriptions_lending_path, params: { lending: { agent_id: agent.id } }
    assert agent.reload.install_sign_in?
    assert_not agent.workspace.reload.install_sign_in?
    delete subscriptions_lending_path, params: { lending: { agent_id: agent.id } }
    assert_not agent.reload.install_sign_in?

    post subscriptions_lending_path, params: { lending: { agent_id: 0 } }
    assert_response :not_found
  end

  test "an admin's console lists what the install's sign-in is lent to, and which workspaces use the gateway's models alone" do
    sign_in_via_ajent
    %w[ anthropic openai-codex openai-chatgpt google-ai-ultra anthropic-api ].each do |provider|
      stub_request(:get, "#{SIDECAR}/v1/subscriptions/#{provider}")
        .to_return(body: { connected: false, configured: true, version: 0, hint: nil, pending: nil, fallback: false }.to_json)
    end
    agent = create_user(name: "Owner").agents.sole
    agent.update!(install_sign_in: true)
    client = Workspace.make(name: "Northwind", owner: agent.user)
    client.update!(install_sign_in: true, gateway_only: true)

    get subscriptions_path
    assert_select "#lendings .ui-row", 2
    assert_select "#lendings", /#{agent.name}/
    assert_select "#lendings", /Northwind/
    assert_select "#gateway_workspaces .ui-row", 1
    assert_select "#gateway_workspaces", /Northwind/
    assert_select "form[action=?]", subscriptions_lending_path
    assert_select "form[action=?]", subscriptions_gateway_workspaces_path
  end

  test "an admin reaches them" do
    sign_in_via_ajent
    %w[ anthropic openai-codex openai-chatgpt google-ai-ultra anthropic-api ].each do |provider|
      stub_request(:get, "#{SIDECAR}/v1/subscriptions/#{provider}")
        .to_return(body: { connected: false, configured: true, version: 0, hint: nil, pending: nil, fallback: false }.to_json)
    end
    get subscriptions_path
    assert_response :success
  end
end
