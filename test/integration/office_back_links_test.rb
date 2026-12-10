require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Every way back to the page headed "Your office" says so:
# the New agent page, a share, a thread on a phone and Settings on a phone.
class OfficeBackLinksTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @agent = @person.agents.sole
  end
  teardown { remove_sidecar_settings }

  test "the New agent page goes back to Your office" do
    get new_agent_path(workspace_id: @agent.workspace_id)

    assert_select "a.app-header__back[href=?]", conversations_path, text: "Your office"
  end

  test "a share goes back to Your office" do
    post shares_path, params: { text: "Milk, eggs" }, headers: { "Sec-Fetch-Site" => "none" }
    get share_path(@person.shares.sole)

    assert_select "a.app-header__back[href=?]", conversations_path, text: "Your office"
  end

  test "a thread goes back to Your office" do
    get conversation_path(@agent.conversation)

    assert_select "a.chat__back[href=?]", conversations_path, text: "Your office"
  end

  test "Settings goes back to Your office" do
    get settings_path

    assert_select "a.settings__up[href=?]", conversations_path, text: "Your office"
  end

  test "Settings' way out, with no agent open, goes to the agents list" do
    get settings_path

    assert_select "a.settings-nav__out[href=?]", conversations_path, text: "‹ Agents"
  end
end
