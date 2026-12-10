require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# In a browser at a phone's width and a laptop's: a
# self-serve owner finds no Workspaces and no New workspace, in her settings,
# her conversations or her account's page, whose way back on a phone is
# Settings. The pages themselves are 404s, which SelfServeWorkspacesListTest
# asserts: here they would be the debug page.
class SelfServeWorkspacesListSystemTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @workspace = User.find_by!(oidc_sub: "42").personal_workspace # tenancy-ok: the signed-in person
    @workspace.update!(self_serve: true)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner finds no Workspaces or New workspace, and her account's page goes back to Settings" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)

      visit settings_path
      assert_link "Your account", href: workspace_path(@workspace)
      assert_not page.has_link?("Workspaces", exact: true, wait: 0), "no Workspaces in Settings at #{width}"

      visit conversations_path
      assert_selector "h1, h2"
      assert_not page.has_link?("New workspace", wait: 0), "no New workspace at #{width}"
      assert_not page.has_link?(href: workspaces_path, wait: 0), "no link to Workspaces at #{width}"

      visit workspace_path(@workspace)
      assert_not page.has_link?(href: workspaces_path, wait: 0), "no way to Workspaces at #{width}"
      if width == 390
        find("a.app-header__back", text: "Settings").click
        assert_current_path settings_path
      end
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
