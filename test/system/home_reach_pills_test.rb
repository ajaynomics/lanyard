require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# Item 33: on her home card, Text her and Email her take the app's one button shape, the rounded rectangle every
# other button has (components.css .button), not a pill of their own, at a phone's width and a laptop's.
class HomeReachPillsTest < ApplicationSystemTestCase
  include AgentTestHelper
  include ActionView::RecordIdentifier

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.update!(name: "Jane", phone_number: "6475550123")
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "Text her and Email her have the one button shape at #{width}" do
      page.current_window.resize_to(width, height)
      with_setting(:mail, :domain, "agents.example.com") { with_setting(:mail, :smtp_address, "smtp.example.com") { visit root_path } }
      button = page.evaluate_script(<<~JS)
        (() => { const a = document.createElement("a"); a.className = "button"; document.body.append(a);
          const r = getComputedStyle(a).borderRadius; a.remove(); return r })()
      JS

      within("##{dom_id(@agent, :home)}") do
        [ "Text her", "Email her" ].each do |name|
          assert_equal button, page.evaluate_script("getComputedStyle(arguments[0]).borderRadius", find_link(name)), name
        end
      end
    ensure
      page.current_window.resize_to(1400, 1400)
    end
  end
end
