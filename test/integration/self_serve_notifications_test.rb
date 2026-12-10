require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/push_test_helper"

# A self-serve owner's Notifications page. One heading, no
# notifications on this device until push works for her, a notice's line in
# her words, and one row for her assistant by name, with no "By agent" or
# workspace name, then "Off stops her “Needs you” emails." Turning them on for this device is refused for her too. Any
# other owner's page is as it was.
class SelfServeNotificationsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include PushTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @workspace = @agent.workspace
  end

  teardown do
    remove_push_settings
    remove_sidecar_settings
  end

  test "a self-serve owner sees one Notifications heading, no device's notifications, and the notice's line in the approved words" do
    @workspace.update!(self_serve: true)
    get settings_notifications_path

    assert_response :success
    assert_select "h1", text: "Notifications", count: 1
    assert_select "h2", text: "Notifications", count: 0
    assert_no_match(/Notifications on this device/, response.body)
    assert_no_match(/This app isn.t set up/, response.body)
    assert_select ".ui-group__help", text: "A notice shows her name and one line: what she needs, or the start of her reply."
    assert_no_match(/A notice says only the agent/, response.body)
    assert_select ".ui-group__help", text: "Off stops her “Needs you” emails."
    assert_no_match(/Between 9 pm and 8 am/, response.body)
  end

  test "a self-serve owner's assistant is one row by her name, with no By agent heading or workspace name" do
    @workspace.update!(self_serve: true, name: "Bakery")
    get settings_notifications_path

    assert_select "#agent_notification_preferences .ui-row", count: 1
    assert_select "#agent_notification_preferences label", text: @agent.name
    assert_select "#agent_notification_preferences select option", count: 3
    assert_select "#agent_notification_preferences select option", text: "Use default"
    assert_select "#agent_notification_preferences select option", text: "On"
    assert_select "#agent_notification_preferences select option", text: "Off"
    assert_select "#agent_notification_preferences h2, #agent_notification_preferences h3", count: 0
    assert_no_match(/By agent/, response.body)
    assert_select "#agent_notification_preferences", text: /Bakery/, count: 0
    assert_no_match(/Use default follows your usual choices/, response.body)
  end

  test "a self-serve owner can't turn on notifications for a browser or the phone app" do
    install_push_settings
    @workspace.update!(self_serve: true)

    post push_subscriptions_path, params: { push_subscription: { endpoint: ENDPOINT, **browser_keys } }
    assert_response :not_found
    post push_devices_path, params: { token: "ab" * 32 }
    assert_response :not_found
    assert_empty @agent.user.push_subscriptions
    assert_empty @agent.user.push_devices
  end

  test "any other owner's Notifications page is as it was" do
    @workspace.update!(name: "Bakery")
    get settings_notifications_path

    assert_select "h2#notifications_title", text: "Notifications"
    assert_match(/Notifications on this device/, response.body)
    assert_match(/This app isn.t set up to send notifications yet/, response.body)
    assert_select ".ui-group__help", text: "A notice says only the agent’s name and a line of what it needs or said."
    assert_select "#agent_notification_preferences h2", text: "By agent"
    assert_select "#agent_notification_preferences h3", text: "Bakery"
    assert_select "#agent_notification_preferences .ui-group__help", text: /Off also stops that agent’s Needs you emails/

    install_push_settings
    post push_subscriptions_path, params: { push_subscription: { endpoint: ENDPOINT, **browser_keys } }
    assert_response :created
  end
end
