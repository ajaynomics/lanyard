require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A team workspace's page is its own page, with a header back to Workspaces at
# every width; only a self-serve owner's, her account, is a Settings tab.
class WorkspacePageLayoutTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
  end

  test "a team workspace's page is outside Settings, with its way back to Workspaces" do
    shared = Workspace.create!(name: "Household")
    shared.memberships.create!(user: @owner, role: "owner")

    get workspace_path(shared)
    assert_response :success
    assert_select ".settings", count: 0
    assert_select ".app-header a.app-header__back[href=?]", workspaces_path, text: "Workspaces"
  end
end
