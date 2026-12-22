require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# D22 item 66: a retired Google Chat connector renders the Unavailable view at
# phone (390 px) and desktop (1280 px) widths without a Connect button or overflow.
class UnavailableChatConnectorTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent(email: "owner@example.test", name: "Test Owner")
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the signed-in test person
    @connector = @user.mcp_servers.build(
      workspace: @user.personal_workspace,
      name: "Google Chat",
      url: "https://chatmcp.googleapis.com/mcp"
    )
    @connector.save!(validate: false)
    assert @connector.unavailable_chat?
  end

  teardown do
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "retired Google Chat connector shows the unavailable view at 390 px and 1280 px" do
    FileUtils.mkdir_p(Rails.root.join("tmp/screenshots"))

    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit connector_path(@connector)

      assert_selector "h1", text: "Google Chat"
      assert_selector ".ui-group__help", text: "Google Chat is not available. Its tools are offered to no agent."
      assert_no_selector "button, a", text: /\A(Connect|Sign in)\z/i, wait: 0
      assert_button "Remove"

      overflow = page.evaluate_script("document.documentElement.scrollWidth - window.innerWidth")
      assert_operator overflow, :<=, 0, "horizontal overflow of #{overflow}px at #{width}px"

      page.save_screenshot(Rails.root.join("tmp/screenshots/unavailable_chat_#{width}.png"))
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
