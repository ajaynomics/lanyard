require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/push_test_helper"

# Settings, Notifications: which kinds of notification the person wants, all on until
# they turn one off, each switch saved as it changes.
class Settings::NotificationsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include PushTestHelper

  setup do
    install_push_settings
    sign_in_via_ajent(name: "Robin")
    @robin = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
  end
  teardown { remove_push_settings }

  test "Notifications shows the three switches, all on at first, and each saves on its own" do
    get settings_notifications_path
    %w[ push_messages push_needs_you push_errors ].each do |choice|
      assert_select "form[action=?][data-controller=autosave] input##{choice}[role=switch][name=?][checked]", settings_notifications_path, "user[#{choice}]"
    end

    patch settings_notifications_path, params: { user: { push_errors: "0" } }
    assert_redirected_to settings_notifications_path
    assert_equal [ true, true, false ], @robin.reload.values_at(:push_messages, :push_needs_you, :push_errors)
    get settings_notifications_path
    assert_select "input#push_errors[checked]", count: 0

    patch settings_notifications_path, params: { user: { push_errors: "1", push_messages: "0" } }
    assert_equal [ false, true, true ], @robin.reload.values_at(:push_messages, :push_needs_you, :push_errors)
  end

  test "only the person's own choices, and only these three, are changed" do
    sam = create_user(name: "Sam")
    patch settings_notifications_path, params: { user: { push_errors: "0", name: "Mallory", id: sam.id } }
    assert_equal [ "Robin", false ], @robin.reload.values_at(:name, :push_errors)
    assert sam.reload.push_errors
  end

  test "an agent preference changes neither the web device nor iPhone permissions" do
    agent = @robin.agents.sole
    subscription = subscribe(@robin)
    iphone = @robin.push_devices.create!(token: "ab" * 32, environment: "sandbox", refused: true)
    before = [ subscription.attributes, iphone.attributes ]

    patch workspace_agent_notification_preference_path(agent.workspace, agent), params: { choice: "on" }
    assert_response :see_other
    assert_equal before, [ subscription.reload.attributes, iphone.reload.attributes ]
    assert_equal [ true, true, true ], @robin.reload.values_at(:push_messages, :push_needs_you, :push_errors)
  end

  # One row (SIGNED-IN-UX plan 1.3): with no device to notify, a card goes on by text or by email
  # (users.when_missed). It shows the saved choice, Then email me at first, and saves as it changes.
  test "If none of my devices get notifications shows the saved choice, Then email me at first, and saves it" do
    get settings_notifications_path
    assert_select "form[action=?][data-controller=autosave] label[for=user_when_missed]", settings_notifications_path, text: /\A\s*If none of my devices get notifications/
    assert_select "#when_missed[aria-label=?]", "If none of my devices get notifications"
    assert_equal [ [ "My devices, or email if none get notifications", "app" ], [ "Then text me", "text" ], [ "Then email me", "email" ] ],
      css_select("select#user_when_missed[name='user[when_missed]'] option").map { [ it.text, it["value"] ] }
    assert_select "select#user_when_missed option[selected]", text: "Then email me", count: 1

    patch settings_notifications_path, params: { user: { when_missed: "text" } }
    assert_redirected_to settings_notifications_path
    assert @robin.reload.when_missed_text?
    assert_equal [ true, true, true ], @robin.values_at(:push_messages, :push_needs_you, :push_errors), "the switches as they were"
    get settings_notifications_path
    assert_select "select#user_when_missed option[selected]", text: "Then text me", count: 1
  end

  test "If none of my devices get notifications refuses any other choice, and keeps hers" do
    patch settings_notifications_path, params: { user: { when_missed: "fax" } }
    assert_response :unprocessable_content
    assert @robin.reload.when_missed_email?
  end

  # The approved words: the same helper on every choice, with a device or none.
  test "the row's helper says requests for a yes go by text or email only while no device gets notifications, on every choice" do
    %w[ email app text ].each do |choice|
      @robin.update!(when_missed: choice)
      get settings_notifications_path
      assert_select "#when_missed .ui-row__detail", text: HELPER, count: 1
    end

    subscribe(@robin)
    get settings_notifications_path
    assert_select "#when_missed .ui-row__detail", text: HELPER, count: 1
    assert_no_match(/None of your devices can get notifications yet/, response.body)
  end

  HELPER = "Requests for your yes come by text or email only if none of your devices get notifications. Once one does, they come there and nowhere else."

  test "without the install's keys the choices aren't offered" do
    with_setting(:web_push, :public_key, nil) { get settings_notifications_path }
    assert_select "#notify_about_title", count: 0
  end
end
