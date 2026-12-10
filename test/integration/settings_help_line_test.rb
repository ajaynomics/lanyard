require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Found on a live install: Settings gave no way to ask for help. The
# sidebar's foot, which on a phone is /settings itself, says where to write.
class SettingsHelpLineTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
  end
  teardown { remove_sidecar_settings }

  test "the foot of the Settings sidebar, and the phone's settings list, offer a hand by email" do
    [ settings_path, agent_path(@agent), settings_account_path ].each do |path|
      get path
      assert_select ".settings__nav > :last-child", text: "Need a hand? support@example.com" do
        assert_select "a[href=?]", "mailto:support@example.com", text: "support@example.com"
      end
    end
  end

  test "the hand it offers is the install's support address" do
    with_setting(:app, :support_address, "help@office.example") { get settings_path }

    assert_select ".settings__nav > :last-child", text: "Need a hand? help@office.example" do
      assert_select "a[href=?]", "mailto:help@office.example"
    end
  end
end
