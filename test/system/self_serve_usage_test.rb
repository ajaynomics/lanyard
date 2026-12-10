require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# In a browser at a phone's width and a laptop's: a
# self-serve owner finds no Usage in her settings or on her account's page.
# The page itself is a 404, which SelfServeUsageTest asserts: here it would be
# the debug page.
class SelfServeUsageSystemTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @workspace = User.find_by!(oidc_sub: "42").personal_workspace # tenancy-ok: the signed-in person
    @workspace.update!(self_serve: true)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner finds no Usage in her settings or on her account's page" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)

      visit settings_path
      assert_link "Your account", href: workspace_path(@workspace)
      assert_not page.has_link?("Usage", wait: 0), "no Usage in Settings at #{width}"

      click_link "Your account"
      assert_current_path workspace_path(@workspace)
      assert_selector "h1"
      assert_not page.has_selector?("#billing", wait: 0), "no Billing at #{width}"
      assert_not page.has_link?(href: workspace_usage_path(@workspace), wait: 0), "no link to Usage at #{width}"
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
