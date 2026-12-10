require "application_system_test_case"

# The way in, as a person meets it in a browser: the provider is the only door, a new
# person claims a username, and the list is asked on every click. The provider is OmniAuth's test mode here (the
# real strategy runs in test/integration/ajent_sign_in_test.rb).
class SignInTest < ApplicationSystemTestCase
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "a stranger meets the sign-in page, signs in with the provider, and signs out" do
    visit "/"

    assert_current_path "/sign_in"
    assert_text "Sign in with your SSO account"
    mock_ajent_auth
    click_button "Continue with SSO"
    assert_selector "h1", exact_text: "Pick your handle."
    click_button "Claim @testoperator"

    assert_selector ".home-card"
    click_button "Sign out"
    assert_current_path "/sign_in"
  end
end
