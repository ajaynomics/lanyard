require "application_system_test_case"

# An install that lists who may sign up (ACCESS__EMAILS), as a stranger meets
# it in a browser: the provider says who they are, the list keeps them out.
class SignUpAllowlistTest < ApplicationSystemTestCase
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "an email not on the list is turned away at the door" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      visit "/sign_in"
      mock_ajent_auth(subject: "sub-stranger", email: "stranger@example.net", ordinary: false)
      click_button "Continue with SSO"

      assert_current_path "/sign_in"
      assert_text "That account is not set up here."
      assert_no_selector "h1", exact_text: "Pick your handle."
    end
  end
end
