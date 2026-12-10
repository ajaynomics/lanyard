require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# Found on a live install: a self-serve owner's workspace page, at a
# phone's width and a laptop's: its name, approvals and tool switches in her
# words, nothing she can't use, and a tool switch that stays as she left it.
class SelfServeWorkspacePageSystemTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @workspace = User.find_by!(oidc_sub: "42").personal_workspace # tenancy-ok: the signed-in person
    @workspace.update!(self_serve: true, name: "Bakery")
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner's workspace page shows only what she uses, in the approved words, with no Tool switches" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit workspace_path(@workspace)

      assert_selector "h1", text: "Bakery"
      # Her business name is the workspace's own, by Change name: not the install's branding (app_name).
      assert_link "Change name", href: edit_workspace_path(@workspace)
      assert_no_field "workspace[app_name]"
      assert_no_field "workspace[accent_hue]"
      assert_no_text "Billed to"
      assert_no_text "Whose model account pays"
      assert_no_link "Agent setups"
      assert_no_text "With inheritance"

      assert_select "workspace[approval_policy]", selected: "Ask before anything (standard)"
      assert_no_text "Install's default"
      within("#approval_policy .ui-group__help") do
        assert_text "Payments and sign-ins always ask, and every step is kept in her conversation."
        assert_no_text "saved API key"
      end
      assert_no_selector "#tool_switches", visible: :all, wait: 0 # No Tool switches for her
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
