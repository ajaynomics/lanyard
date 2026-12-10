require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Agents::NotificationPreferencesControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    sign_in_via_ajent(name: "Aster")
    @aster = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @fern = create_user(name: "Fern", email: "member@example.com")
    @workspace = Workspace.create!(name: "Household")
    @asters_membership = @workspace.memberships.create!(user: @aster, role: "owner")
    @ferns_membership = @workspace.memberships.create!(user: @fern, role: "member")
    @agent = @aster.start_agent("Scout", workspace: @workspace)
    @foreign = create_user(name: "Taylor").agents.sole
  end

  test "both pages use the same form and only the signed-in member's choice" do
    get agent_path(@agent)
    assert_choice "default", "#agent_notifications"
    patch preference_path, params: { choice: "on" }
    assert_redirected_to agent_path(@agent)
    get agent_path(@agent)
    assert_choice "on", "#agent_notifications"

    get settings_notifications_path
    assert_choice "on", "#agent_notification_preferences"
    assert_select "#agent_notification_preferences form[action=?]", preference_path(@foreign, workspace: @foreign.workspace), count: 0
    get settings_notifications_path, headers: { "User-Agent" => "Example; Hotwire Native iOS; Turbo Native iOS" }
    assert_select "#native_notifications"
    assert_choice "on", "#agent_notification_preferences"

    reset!
    sign_in_via_ajent(name: "Fern", subject: @fern.oidc_sub, email: @fern.email)
    get agent_path(@agent)
    assert_choice "default", "#agent_notifications"
    patch preference_path, params: {
      choice: "off", user_id: @aster.id, membership_id: @asters_membership.id, agent_id: @foreign.id, workspace_id: @foreign.workspace_id
    }, headers: { "Referer" => settings_notifications_url }
    assert_redirected_to settings_notifications_path

    assert_equal true, @asters_membership.notification_preferences.find_by!(agent: @agent).enabled
    assert_equal false, @ferns_membership.notification_preferences.find_by!(agent: @agent).enabled
    assert @fern.reload.push_needs_you
    assert @agent.reload.priority_notifications?

    patch preference_path, params: { choice: "default" }
    assert_empty @ferns_membership.notification_preferences
    assert_equal 1, @asters_membership.notification_preferences.count
  end

  test "unknown choices and noncanonical, foreign, removed or moved agents cannot be edited" do
    patch preference_path, params: { choice: "maybe" }
    assert_response :bad_request
    patch preference_path("#{@agent.to_param}-alias"), params: { choice: "off" }
    assert_response :not_found
    patch preference_path(@foreign), params: { choice: "on" }
    assert_response :not_found
    patch preference_path(@foreign, workspace: @foreign.workspace), params: { choice: "on" }
    assert_response :not_found

    @agent.move_to(@aster.personal_workspace, by: @aster)
    patch preference_path, params: { choice: "on" }
    assert_response :not_found, "a stale form can't edit a preference in the new workspace, even as its owner"
    @agent.move_to(@workspace, by: @aster)

    reset!
    sign_in_via_ajent(name: "Fern", subject: @fern.oidc_sub, email: @fern.email)
    @ferns_membership.destroy!
    patch preference_path, params: { choice: "on" }
    assert_response :not_found
    assert_empty @asters_membership.notification_preferences
  end

  private
    def preference_path(agent = @agent, workspace: @workspace) = workspace_agent_notification_preference_path(workspace, agent)

    def assert_choice(value, selector)
      assert_select "#{selector} form[action=?][data-controller=autosave] select[name=choice] option[value=?][selected]",
        preference_path, value
    end
end
