require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner's "Your account" page at a phone's
# width and a laptop's: her business's name, Change name, "Before she acts"
# in the approved words, and no turning tools off.
class SelfServeAccountSystemTest < ApplicationSystemTestCase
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

  test "a self-serve owner's account page has her business's name, Change name, Before she acts and no turning tools off" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit workspace_path(@workspace)

      assert_selector "h1", text: "Bakery"
      assert_link "Change name", href: edit_workspace_path(@workspace)
      assert_no_link "Rename"
      assert_not page.has_text?("Your own workspace", wait: 0), "no own-workspace line"

      assert_select "Before she acts", selected: "Ask before anything (standard)"
      assert_text "What she checks with you first."
      assert_selector "#approval_policy option", text: "Ask before anything that reaches other people"
      assert_selector "#approval_policy .ui-group__help",
        exact_text: "Ask before anything: she checks with you before she changes anything outside #{Brand.install.name}. Ask before anything that reaches other people: she drafts and books on her own, and checks with you before anything goes to someone else. Either way, once you tap “Always” for someone, her mail to them goes without asking. Payments and sign-ins always ask, and every step is kept in her conversation."

      assert_not page.has_text?(/turn tools off/i, wait: 0), "no turning tools off"
      assert_no_selector "#workspace_disabled_tools", visible: :all
    end

    click_on "Change name"
    assert_selector "h1", text: "Change name"
    assert_field "workspace[name]", with: "Bakery"
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  test "a self-serve owner's instructions, name hint and saved approvals are in the approved words" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit workspace_path(@workspace)

      assert_selector "#instruction_change_permissions_title", text: /\AHer instructions\z/i # upper-cased by .ui-group__title on some pages
      assert_select "Ask before she changes her own instructions", selected: "Use default", options: [ "Use default", "Ask", "Don’t ask" ]
      assert_selector "#instruction_change_permissions .ui-group__help", exact_text: "She asks you first."

      select "Ask before anything that reaches other people", from: "Before she acts"
      within("#approval_policy") { click_on "Save" }
      assert_text "Saved. Before she acts: Ask before anything that reaches other people."
      select "Ask before anything (standard)", from: "Before she acts"
      within("#approval_policy") { click_on "Save" }
      assert_text "Saved. Before she acts: Ask before anything."

      visit edit_workspace_path(@workspace)
      assert_selector ".field__hint", exact_text: "Your business name. Leave it blank to use your own name."
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
