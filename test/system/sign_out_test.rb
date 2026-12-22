require "application_system_test_case"

# Sign out ends the person's session at the provider too, not only here (OIDC
# RP-Initiated Logout). Before, the provider kept it, so "Hire yours →" straight after
# signing out said "Already signed in." The stand-in provider (BrowserAjent)
# runs on this machine, where the browser can reach it, and ends its session
# only for a sign-out that names this app: the ID token it gave at sign-in
# or, for a session without one, the app's client_id.
class SignOutTest < ApplicationSystemTestCase
  setup { @test_mode = OmniAuth.config.test_mode }

  teardown do
    OmniAuth.config.test_mode = @test_mode
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "sign out, then Hire yours shows the sign-in page, not 'Already signed in.'" do
    with_setting(:app, :sign_up_card, true) do
      visit "#{browser_ajent.base_url}/sign_in"
      assert_text "Signed in at the provider."

      sign_in_via_ajent(id_token: "id-token-from-ajent")
      visit settings_account_path
      click_button "Sign out"
      assert_current_path "/sign_in"
      assert_equal [ { "id_token_hint" => "id-token-from-ajent", "post_logout_redirect_uri" => "#{Capybara.current_session.server.base_url}/" } ],
        browser_ajent.sign_outs

      # Hire yours goes to the provider itself now, not OmniAuth's test mode.
      OmniAuth.config.test_mode = false
      click_button "Hire yours →"
      assert_text "Sign in to the provider"
      assert_no_text "Already signed in."
    end
  end

  test "a session without an ID token still ends the provider's, by naming this app's client" do
    with_setting(:app, :sign_up_card, true) do
      visit "#{browser_ajent.base_url}/sign_in"
      assert_text "Signed in at the provider."

      sign_in_via_ajent
      visit settings_account_path
      click_button "Sign out"
      assert_current_path "/sign_in"
      assert_equal [ { "client_id" => Rails.application.config.x.oidc.client_id, "post_logout_redirect_uri" => "#{Capybara.current_session.server.base_url}/" } ],
        browser_ajent.sign_outs

      OmniAuth.config.test_mode = false
      click_button "Hire yours →"
      assert_text "Sign in to the provider"
      assert_no_text "Already signed in."
    end
  end
end
