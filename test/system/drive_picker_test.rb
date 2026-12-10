require "application_system_test_case"

# The owner opens their Google Drive connector in a real browser and finds
# Google's Picker offered as Choose files, where the install has its browser
# key. Pressing it reaches Google, so the test stops at the button.
class DrivePickerSystemTest < ApplicationSystemTestCase
  setup do
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @drive = @user.mcp_servers.create!(**McpServer.gallery_attributes(:drive), name: "drive", tools: [], refreshed_at: Time.current,
      oauth_tokens: { "access_token" => "drive-token", "refresh_token" => "r", "expires_at" => 1.hour.from_now.to_i })
  end
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "the owner opens Google Drive's connector and sees Choose files" do
    with_setting(:connectors, :apps, { google: { client_id: "123456789012-abc.apps.googleusercontent.com", client_secret: "made-up-secret",
        picker_api_key: "made-up-browser-key" } }) do
      visit connector_path(@drive)
      assert_selector "h1", text: "Google Drive"
      assert_button "Choose files"
      assert_text "Only the files you choose, and the ones your assistant makes, are open to it."
    end
  end
end
