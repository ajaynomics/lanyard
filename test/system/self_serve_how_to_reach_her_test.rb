require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# In a browser at a phone's width and a laptop's: a
# self-serve owner's How to reach her in the approved words, with no sending hours,
# Always Bcc or CalDAV sign-in.
class SelfServeHowToReachHerSystemTest < ApplicationSystemTestCase
  include AgentTestHelper
  include EmailTestHelper
  include VoipmsTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    install_voipms_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @agent.update!(name: "Rosa", phone_number: "6475550123",
      caldav_username: "rosa@agents.example", caldav_password: "synthetic-dav-password-1", mailbox_created_at: Time.current)
    @agent.workspace.update!(self_serve: true)
  end

  teardown do
    remove_voipms_settings
    remove_email_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner's How to reach her, in the approved words, at 390 and 1280" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit agent_channels_path(@agent)

      assert_selector "h1", text: "How to reach her"
      assert_selector "p.muted", text: "Her email address, phone number and calendar."
      assert_selector "section[aria-labelledby=channel_email]", text: @agent.email_address
      assert_selector "section[aria-labelledby=channel_email] .ui-group__help", text: "Mail to this address reaches her. Her replies to you don’t need your yes. Other mail she sends waits for it, unless you told her “Always” for that person."
      assert_no_selector "#sending_hours", wait: 0
      assert_selector "#phone_number", text: "(647) 555-0123"
      # The titles are uppercased by CSS: matched by selector, its text ignoring case.
      assert_selector "#phone_calendar h2", text: /\Aadd to your phone\z/i
      assert_selector "#phone_calendar .ui-row__label", text: "Her calendar on your phone, read only."
      assert_link "Subscribe"
      assert_button "Reset link"
      assert_selector "#phone_calendar .ui-group__help", text: "Makes a new link. The old one stops working."

      assert_no_button "Remove", wait: 0
      assert_no_button "Show password once", wait: 0
      [ "Bcc", "CalDAV URL", "Username", "rosa@agents.example" ].each do |hidden|
        assert_not page.has_text?(hidden, wait: 0), "no #{hidden} at #{width}"
      end
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
