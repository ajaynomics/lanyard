require "application_system_test_case"

# An install that lists who may sign up (ACCESS__EMAILS), as a stranger meets
# it in a browser: the provider says who they are, the list keeps them out
# and puts them on its waitlist.
class SignUpAllowlistTest < ApplicationSystemTestCase
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "an email not on the list is turned away at the door" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      visit "/sign_in"
      mock_ajent_auth(subject: "sub-stranger", email: "stranger@example.net", ordinary: false)
      click_button "Continue with SSO"

      assert_current_path "/sign_in"
      assert_text "You’re on the waitlist. We’ll email you when you’re in."
      assert_no_selector "h1", exact_text: "Pick your handle."
    end
  end

  test "in the paperwork look, a waitlisted stranger sees only the waitlist" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      with_setting(:app, :paperwork_look, true) do
        with_setting(:app, :sign_up_card, true) do
          visit "/sign_in"
          mock_ajent_auth(subject: "sub-stranger", email: "stranger@example.net", ordinary: false)
          click_button "Continue with SSO"

          assert_current_path "/sign_in"
          assert_selector "h1", exact_text: "You’re on the waitlist."
          assert_no_text "Your assistant is at her desk."
          assert_no_button "Continue with SSO"
          assert_no_button "Hire yours →"
        end
      end
    end
  end
end
