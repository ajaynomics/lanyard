require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# Model sign-ins and keys below the workspace, in a browser: a workspace's
# owner saves a key for one agent alone on its Models page, and an admin lends
# the install's sign-in to a workspace and puts one on the gateway's models
# alone from the install's console. Every key is made up; nothing calls a provider.
class CredentialsByLevelTest < ApplicationSystemTestCase
  include AgentTestHelper

  KEY = "sk-ant-test-made-up-for-tests-1234".freeze

  setup { install_sidecar_settings }
  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "the owner saves a Claude API key for one agent from its settings, its secret not shown back" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    agent = User.find_by!(oidc_sub: "owner").agents.first # tenancy-ok: the person this test signed in

    visit agent_path(agent)
    # The agent's own section in the sidebar, not the workspace's Models above it.
    find(".settings-nav__section", text: "Models").click
    assert_current_path agent_credentials_path(agent)
    assert_selector "#credentials", text: /none yet/i
    select "Claude API key", from: "What you’re adding"
    fill_in "Token or key", with: KEY
    click_on "Save"

    assert_current_path agent_credentials_path(agent)
    assert_selector "#credentials .ui-row", text: /Claude API key\s+ends in 1234/i
    assert_equal KEY, agent.credentials.sole.key
    assert_not_includes page.html, KEY
  end

  test "an admin lends the install's sign-in to a workspace and puts one on the gateway's models alone" do
    %w[ anthropic openai-codex openai-chatgpt google-ai-ultra anthropic-api ].each do |provider|
      stub_request(:get, "#{SIDECAR}/v1/subscriptions/#{provider}")
        .to_return(body: { connected: false, configured: true, version: 0, hint: nil, pending: nil, fallback: false }.to_json)
    end
    client = Workspace.make(name: "Northwind", owner: create_user(name: "Owner"))
    sign_in_via_ajent

    visit subscriptions_path
    within("#lendings") do
      fill_in "Workspace number", with: client.id
      click_on "Lend"
    end
    assert_selector "#lendings .ui-row", text: "Northwind"
    assert client.reload.install_sign_in?

    within("#gateway_workspaces") do
      fill_in "Workspace number", with: client.id
      click_on "Turn on"
    end
    assert_selector "#gateway_workspaces .ui-row", text: "Northwind"
    assert client.reload.gateway_only?

    within("#gateway_workspaces") { click_on "Turn off" }
    within("dialog#confirm[open]") { click_on "Turn off" }
    assert_no_selector "#gateway_workspaces .ui-row"
    assert_not client.reload.gateway_only?
  end
end
