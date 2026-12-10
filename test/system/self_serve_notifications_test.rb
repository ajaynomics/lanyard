require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner's Notifications page at a phone's
# width and a laptop's: one heading, no device's notifications, and her
# assistant's row by name, whose choice stays, under the notice's and Off's
# lines in her words.
class SelfServeNotificationsSystemTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true, name: "Bakery")
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner's Notifications page has one heading and her assistant's row by name, in the approved words" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit settings_notifications_path

      assert_selector "h1", text: "Notifications", count: 1
      assert_no_selector "h2", text: /\ANotifications\z/i
      assert_not page.has_text?("Notifications on this device", wait: 0), "no device's notifications"
      assert_not page.has_text?("isn’t set up", wait: 0), "no line about the app not being set up"
      assert_not page.has_text?(/by agent/i, wait: 0), "no By agent heading"
      assert_not page.has_text?("Bakery", wait: 0), "no workspace name"
      assert_selector "#agent_notification_preferences .ui-group__help", exact_text: "Off stops her “Needs you” emails."
      assert_selector "#agent_notification_preferences .ui-group__help",
        exact_text: "A notice shows her name and one line: what she needs, or the start of her reply."
      assert_not page.has_text?("Between 9 pm and 8 am", wait: 0), "no quiet hours"
      assert_selector "#agent_notification_preferences .ui-row", count: 1
      assert_select @agent.name, selected: "Use default"
    end

    select "Off", from: @agent.name
    assert_selector ".settings__saved span", text: "Saved"
    visit settings_notifications_path
    assert_select @agent.name, selected: "Off"
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
