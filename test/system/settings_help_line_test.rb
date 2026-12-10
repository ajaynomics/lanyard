require "application_system_test_case"

# Found on a live install: "Need a hand?" at the foot of Settings'
# sidebar on a laptop, and of the settings list on a phone at 390 px.
class SettingsHelpLineSystemTest < ApplicationSystemTestCase
  setup { sign_in_via_ajent }
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "Settings offers a hand by email, beside the sidebar and on the phone's list" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit settings_path

      within(".settings__nav") do
        assert_text "Need a hand? support@example.com"
        assert_selector "a[href='mailto:support@example.com']", text: "support@example.com"
      end
    end
  end
end
