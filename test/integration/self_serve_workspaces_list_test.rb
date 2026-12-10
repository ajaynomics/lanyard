require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner has one workspace, her account, so no
# Workspaces list and no New workspace. Both are not found from her
# workspace, and nothing she sees links to them. An ordinary owner's are as
# they were.
class SelfServeWorkspacesListTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @workspace = @user.personal_workspace
    @agent = @workspace.agents.sole
  end

  teardown { remove_sidecar_settings }

  test "a self-serve owner's Workspaces list and New workspace are not found, and nothing links to them" do
    @workspace.update!(self_serve: true)

    get workspaces_path
    assert_response :not_found
    get new_workspace_path
    assert_response :not_found
    assert_no_difference -> { Workspace.count } do
      post workspaces_path, params: { workspace: { name: "Another" } }
    end
    assert_response :not_found

    [ settings_path, workspace_path(@workspace), conversations_path, workspaces_overview_path, new_agent_move_path(@agent) ].each do |path|
      get path
      assert_response :success, path
      assert_select "a[href=?]", workspaces_path, { count: 0 }, path
      assert_select "a[href=?]", new_workspace_path, { count: 0 }, path
    end
    get workspace_path(@workspace)
    assert_select "a.app-header__back[href=?]", settings_path, text: "Settings"
  end

  test "an ordinary owner's Workspaces list and New workspace are as they were" do
    get workspaces_path
    assert_response :success
    assert_select "a[href=?]", new_workspace_path, text: "New workspace"
    get new_workspace_path
    assert_response :success
    post workspaces_path, params: { workspace: { name: "Another" } }
    assert_redirected_to workspace_path(@user.owned_workspaces.find_by!(name: "Another"))

    get settings_path
    assert_select "a.settings-nav__link[href=?]", workspaces_path, text: "Workspaces"
    get conversations_path
    assert_select "a[href=?]", new_workspace_path, text: "New workspace"
    get workspace_path(@workspace)
    assert_select "a.app-header__back[href=?]", workspaces_path, text: "Workspaces"
  end
end
