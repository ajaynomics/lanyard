require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# Someone signed out presses the link in her welcome email, signs in, and is on
# her setup page, on a phone and a laptop. The provider is
# stood in for here: where its own pages lead is its app's to test.
class WelcomeEmailSetupLinkTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    @user = create_user(name: "Robin Lee", email: "robin@example.com")
    @user.update!(username: "robin")
    @agent = @user.agents.sole
    @agent.workspace.update!(self_serve: true)
    create_conversation(@agent)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
    page.current_window.resize_to(1400, 1400)
  end

  test "signed out, the email's link leads through sign-in to her setup page, and to no page about passkeys" do
    link = WelcomeMailer.welcome(@user, @agent).body.to_s[/^First, connect your tools so I can get to work:\r?\n(\S+)/, 1]
    mock_ajent_auth(subject: @user.oidc_sub, email: @user.email, name: @user.name)

    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      Capybara.reset_sessions!
      page.current_window.resize_to(width, height)
      visit URI(link).path
      assert_current_path sign_in_path
      find(".sign-in__door").click
      assert_current_path setup_path
      assert_selector "h1", text: "Say hello to #{@agent.name}."
      assert_no_text(/passkey/i)
    end
  end
end
