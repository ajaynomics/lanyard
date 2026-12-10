require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner has no Usage. Its tokens, cache, API
# prices and model names are not for her, and billing isn't on. The page is
# not found, and neither her settings nor her account's page link to it. An
# ordinary owner's Usage is as it was.
class SelfServeUsageTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @workspace = User.find_by!(oidc_sub: "42").personal_workspace # tenancy-ok: the test reads the person it signed in
  end

  teardown { remove_sidecar_settings }

  test "a self-serve owner's Usage is not found, and nothing links to it" do
    @workspace.update!(self_serve: true)

    get workspace_usage_path(@workspace)
    assert_response :not_found
    get workspace_usage_path(@workspace, from: "2026-11-01", to: "2026-11-30")
    assert_response :not_found

    [ settings_path, workspace_path(@workspace), workspace_connectors_path(@workspace) ].each do |path|
      get path
      assert_response :success, path
      assert_select "a[href^=?]", workspace_usage_path(@workspace), { count: 0 }, path
      assert_select "#billing", { count: 0 }, path
    end
  end

  test "an ordinary owner's Usage is as it was" do
    get workspace_usage_path(@workspace)
    assert_response :success
    get settings_path
    assert_select "a.settings-nav__link[href=?]", workspace_usage_path(@workspace), text: "Usage"
    get workspace_path(@workspace)
    assert_select "#billing a[href=?]", workspace_usage_path(@workspace)
  end
end
