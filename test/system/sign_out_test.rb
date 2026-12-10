require "application_system_test_case"

# Sign out ends the person's session at the provider too, not only here (OIDC
# RP-Initiated Logout). Before, the provider kept it, so "Hire yours →" straight after
# signing out said "Already signed in." The stand-in provider runs on this
# machine, where the browser can reach it: it remembers who is signed in by its
# own cookie, as the real one does. Its discovery document reaches the app through
# WebMock, at the issuer the app is configured with.
class SignOutTest < ApplicationSystemTestCase
  class Ajent
    def call(env)
      request = Rack::Request.new(env)
      case request.path
      when "/sign_in"
        page("Signed in at the provider.") { Rack::Utils.set_cookie_header!(it, "ajent", value: "1", path: "/") }
      when "/authorize"
        page(request.cookies["ajent"] ? "Already signed in." : "Sign in to the provider")
      when "/logout"
        [ 303, { "location" => request.params["post_logout_redirect_uri"].presence || "/sign_in" }, [] ]
          .tap { Rack::Utils.delete_cookie_header!(it[1], "ajent", path: "/") }
      else [ 404, {}, [] ]
      end
    end

    private
      def page(text)
        headers = { "content-type" => "text/html" }
        yield headers if block_given?
        [ 200, headers, [ "<!doctype html><title>Provider</title><p>#{text}</p>" ] ]
      end
  end

  setup do
    @ajent = Capybara::Server.new(Ajent.new).boot
    issuer = Rails.application.config.x.oidc.issuer
    stub_request(:get, "https://#{URI(issuer).host}/.well-known/openid-configuration").to_return(
      headers: { "content-type" => "application/json" },
      body: { issuer: issuer, authorization_endpoint: "#{@ajent.base_url}/authorize", end_session_endpoint: "#{@ajent.base_url}/logout",
              token_endpoint: "#{issuer}/oidc/token", userinfo_endpoint: "#{issuer}/oidc/userinfo", jwks_uri: "#{issuer}/oidc/jwks",
              response_types_supported: %w[ code ], subject_types_supported: %w[ public ],
              id_token_signing_alg_values_supported: %w[ RS256 ] }.to_json)
    @test_mode = OmniAuth.config.test_mode
  end

  teardown do
    OmniAuth.config.test_mode = @test_mode
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "sign out, then Hire yours shows the sign-in page, not 'Already signed in.'" do
    skip "Quarantined: cable stuck connecting on PG system (seed 57892, \"Item does not match the provided selector\"). Owner: core, the cable cause-hunt on fix/system-cable-connected, which removes this skip."
    with_setting(:app, :sign_up_card, true) do
      visit "#{@ajent.base_url}/sign_in"
      assert_text "Signed in at the provider."

      sign_in_via_ajent(id_token: "id-token-from-ajent")
      visit settings_account_path
      click_button "Sign out"
      assert_current_path "/sign_in"

      # Hire yours goes to the provider itself now, not OmniAuth's test mode.
      OmniAuth.config.test_mode = false
      click_button "Hire yours →"
      assert_text "Sign in to the provider"
      assert_no_text "Already signed in."
    end
  end
end
