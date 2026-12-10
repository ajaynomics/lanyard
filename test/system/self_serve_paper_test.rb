require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner's signed-in pages, in the paperwork look: the header bar
# is the page's ground, #faf6ee, and Your account's setting rows are paper,
# #fffdf8, with no pink tint in either.
class SelfServePaperTest < ApplicationSystemTestCase
  include AgentTestHelper

  GROUND = "rgb(250, 246, 238)".freeze
  PAPER = "rgb(255, 253, 248)".freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @workspace = User.find_by!(oidc_sub: "42").personal_workspace # tenancy-ok: the signed-in person
    @workspace.update!(self_serve: true)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "Your account's header is the ground and its setting rows are paper" do
    with_setting(:app, :paperwork_look, true) do
      page.current_window.resize_to(1280, 900)
      visit workspace_path(@workspace)

      assert_selector "#approval_policy .ui-row"
      assert_equal GROUND, computed(".app-header", "background-color")
      assert_equal PAPER, computed("#approval_policy .ui-group__rows", "background-color")
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  private
    def computed(selector, property)
      page.evaluate_script("getComputedStyle(document.querySelector(#{selector.to_json})).getPropertyValue(#{property.to_json})")
    end
end
