require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# On a phone, someone new picks their username on the card. "fern" is theirs, and their
# assistant's address starts with it; one another has is refused under the field, in the username page's words.
class SignUpUsernameTest < ApplicationSystemTestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    @texts = stub_voipms
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    page.current_window.resize_to(390, 844)
  end
  teardown do
    remove_sidecar_settings
    remove_voipms_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "at 390, a username picked on the card is theirs and starts her address; a taken one is refused under it" do
    User.create!(oidc_sub: "robin-old", email: "robin@example.com", username: "taken") # tenancy-ok: another person, install-wide
    with_setting(:app, :sign_up_card, true) do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
      assert_field "sign_up_username", with: "marcoexample"

      fill_in "sign_up_username", with: "taken"
      fill_in "sign_up_number", with: "(604) 555-0199"
      fill_in "sign_up_address", with: "12 Main Street"
      check "sign_up_emergency_notice"
      check "sign_up_terms"
      click_on "Sign the offer"
      assert_selector "#sign_up_username_error", exact_text: "@taken is taken"

      fill_in "sign_up_username", with: "fern"
      check "sign_up_emergency_notice"
      check "sign_up_terms"
      click_on "Sign the offer"
      assert_selector ".home-card h2"

      person = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in
      assert_equal "fern", person.username
      assert_equal "#{person.starter.name.parameterize}.fern", person.starter.email_local_part
    end
  end
end
