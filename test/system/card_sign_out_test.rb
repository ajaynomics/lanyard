require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# The sign-up card holds whoever hasn't signed it (ApplicationController#hold_for_the_sign_up_card), so Settings,
# which sends her back to it, has no place in its header: her way out is Sign out, at a phone's width as at a
# laptop's. Every other page's header is as it was: at a phone's width, Settings, where she signs out.
class CardSignOutTest < ApplicationSystemTestCase
  include AgentTestHelper, VoipmsTestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    stub_voipms
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "on the card at #{width}, the header's one way out is Sign out, and it signs her out" do
      page.current_window.resize_to(width, height)
      with_setting(:app, :sign_up_card, true) do
        sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
        assert_selector "h1", text: "Shortest hiring process you’ll ever run."

        within(".app-header") do
          assert_no_link "Settings"
          click_on "Sign out"
        end
        assert_current_path sign_in_path
        visit root_path
        assert_current_path sign_in_path
      end
    ensure
      page.current_window.resize_to(1400, 1400)
    end
  end

  test "any other page's header at 390 is as it was: Settings, and Sign out kept for Settings" do
    page.current_window.resize_to(390, 844)
    sign_in_via_ajent
    visit conversations_path

    within(".app-header", visible: :all) do
      assert_link "Settings", visible: :all
      assert_no_button "Sign out"
      assert_button "Sign out", visible: :hidden
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
