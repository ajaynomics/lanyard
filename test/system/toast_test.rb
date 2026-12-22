require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A notice toast removes itself after 6 s in production (layouts/_flash,
# toast_controller.js). System tests render the dismiss timeout as 0 so a slow
# CI runner never loses a flash before an assertion reads it, while a positive
# timeout still auto-dismisses the notice.
class ToastSystemTest < ApplicationSystemTestCase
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

  test "a notice toast stays in system tests with no auto-dismiss timer" do
    visit workspace_path(@workspace)
    select "Ask before anything that reaches other people", from: "Before she acts"
    within("#approval_policy") { click_on "Save" }

    assert_selector "#flash .flash[role=status][data-toast-dismiss-after-value='0']",
      text: "Saved. Before she acts: Ask before anything that reaches other people."
    timer = page.evaluate_script(<<~JS)
      (() => {
        const el = document.querySelector("#flash .flash[role=status]")
        return window.Stimulus.getControllerForElementAndIdentifier(el, "toast")?.timer ?? null
      })()
    JS
    assert_nil timer, "system tests must not start the self-dismiss timer on notices"
  end

  test "a positive dismiss timeout removes the notice automatically" do
    previous = ApplicationHelper.toast_dismiss_ms
    ApplicationHelper.toast_dismiss_ms = 1
    visit workspace_path(@workspace)
    select "Ask before anything that reaches other people", from: "Before she acts"
    within("#approval_policy") { click_on "Save" }

    assert_no_selector "#flash .flash[role=status]", wait: 2
  ensure
    ApplicationHelper.toast_dismiss_ms = previous
  end
end
