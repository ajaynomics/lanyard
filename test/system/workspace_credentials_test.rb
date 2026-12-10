require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A workspace's Models page (Workspaces::CredentialsController) in a browser:
# its owner saves a key and sees it saved, shown only by its end, and a member
# who doesn't own the workspace finds no such page. The key is made up, and
# saving it calls no provider.
class WorkspaceCredentialsTest < ApplicationSystemTestCase
  include AgentTestHelper

  KEY = "sk-ant-test-made-up-for-tests-0000".freeze

  setup { install_sidecar_settings }
  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "the owner saves a Claude API key and sees it saved, its secret not shown back" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in

    visit workspace_credentials_path(workspace)
    assert_selector "#credentials", text: /none yet/i
    select "Claude API key", from: "What you’re adding"
    fill_in "Token or key", with: KEY
    click_on "Save"

    assert_current_path workspace_credentials_path(workspace)
    assert_selector "#credentials .ui-row", text: /Claude API key\s+ends in 0000/i
    assert_equal KEY, workspace.credentials.sole.key
    assert_no_text KEY
    assert_not_includes page.html, KEY
  end

  test "on the phone, the way back is green and a wrong-prefix error keeps its prefix on one line" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in
    page.current_window.resize_to(390, 844)

    with_setting(:app, :paperwork_look, true) do
      visit workspace_credentials_path(workspace)
      assert_equal "rgb(31, 61, 47)", page.evaluate_script("getComputedStyle(document.querySelector('.app-header__back')).color")
      select "Claude plan (paid)", from: "What you’re adding"
      fill_in "Token or key", with: KEY
      click_on "Save"
      assert_selector ".field__error", text: "That doesn’t look like a Claude token. It starts with sk-ant-oat."
      assert_equal "nowrap", page.evaluate_script("getComputedStyle(document.querySelector('.field__error .nowrap')).whiteSpace")
    end
  end

  test "a member who doesn't own the workspace finds its Models page not on file" do
    workspace = Workspace.make(name: "Pilot", owner: create_user(name: "Owner"))
    workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => KEY })
    sign_in_via_ajent(subject: "member", email: "member@example.com", name: "Member")
    workspace.memberships.create!(user: User.find_by!(oidc_sub: "member"), role: "member") # tenancy-ok: the person this test signed in

    assert_not_found workspace_credentials_path(workspace)
    assert_no_text(/Claude API key/i)
    assert_not_includes page.html, KEY
  end

  private
    # The page a person is shown, not the developer's exception page the test server would show.
    def assert_not_found(path)
      env = Rails.application.env_config
      detailed, env["action_dispatch.show_detailed_exceptions"] = env["action_dispatch.show_detailed_exceptions"], false
      visit path
      assert_title(/Not on file/)
    ensure
      env["action_dispatch.show_detailed_exceptions"] = detailed
    end
end
