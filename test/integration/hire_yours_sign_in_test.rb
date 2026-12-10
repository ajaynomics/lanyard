require "test_helper"
require_relative "../test_helpers/fake_ajent"

# "New here? Hire yours" on the sign-in page starts the provider's sign-in, the same
# POST as "Continue with SSO". It once linked to the card, which sends a
# signed-out visitor back to sign-in, so the page looped.
class HireYoursSignInTest < ActionDispatch::IntegrationTest
  include FakeAjentTestHelper

  test "a signed-out visitor's Hire yours posts to the provider, and never links to the card" do
    with_setting(:app, :sign_up_card, true) do
      get sign_in_path

      assert_select "form[action=?][method=post]", ajent_auth_path, text: "Hire yours →" do
        assert_select "input[type=hidden][name=prompt][value=create]"
      end
      assert_select "a[href=?]", edit_sign_up_path, false
    end
  end

  test "prompt=create reaches the provider's authorize request; Continue with SSO asks for no prompt" do
    test_mode = OmniAuth.config.test_mode
    OmniAuth.config.test_mode = false
    stub_request(:any, FakeAjent::URLS).to_rack(FakeAjent.new)

    post ajent_auth_path, params: { prompt: "create" }
    assert_equal "create", authorize_params["prompt"]

    post ajent_auth_path
    assert_nil authorize_params["prompt"]

    post ajent_auth_path, params: { prompt: "none" }
    assert_nil authorize_params["prompt"], "only prompt=create passes through"
  ensure
    OmniAuth.config.test_mode = test_mode
  end

  private
    def authorize_params
      assert_match %r{/oidc/authorize\?}, response.location
      Rack::Utils.parse_query(URI(response.location).query)
    end
end
