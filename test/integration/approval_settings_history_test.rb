require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class ApprovalSettingsHistoryTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    sign_in_via_ajent(name: "Orchard Owner")
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: the person the request signed in
    @workspace = Workspace.make(name: "Orchard", owner: @owner)
    @agent = @workspace.agents.create!(user: @owner, name: "Juniper", instructions: "Help in the orchard.", model: Agent.models.first)
    @now = Time.utc(2026, 12, 2, 14, 10)
  end

  test "an agent email switch change records who changed it, both values and the server time" do
    travel_to @now do
      patch agent_path(@agent), params: { agent: { asks_every_email: "1" } }
      assert_response :see_other
      assert @agent.reload.asks_every_email?
    end

    get agent_permissions_path(@agent)
    assert_response :ok
    assert_select "#approval_changes li", count: 1, text: /Ask before every email.*Off → On.*Orchard Owner/m
    assert_select "#approval_changes time[datetime='#{@now.iso8601}']", count: 1
  end

  test "a workspace policy change records who changed it, both values and the server time" do
    travel_to @now do
      patch workspace_approval_policy_path(@workspace), params: { workspace: { approval_policy: "others" } }
      assert_response :see_other
      assert_equal "others", @workspace.reload.approval_policy
    end

    get agent_permissions_path(@agent)
    assert_response :ok
    assert_select "#approval_changes li", count: 1, text: /Workspace approval policy.*Install's default → Ask before what reaches other people.*Orchard Owner/m
    assert_select "#approval_changes time[datetime='#{@now.iso8601}']", count: 1
  end

  test "a change names the verified address it was made under, and a person since deleted as such" do
    # Signed in again elsewhere under a new address, the person's older session still carries the address it verified.
    @owner.update!(email: "renamed@example.com")
    patch agent_path(@agent), params: { agent: { asks_every_email: "1" } }
    member = create_user(name: "Orchard Member", email: "member@example.com")
    @workspace.memberships.create!(user: member, role: "member")
    sign_in_via_ajent(subject: member.oidc_sub, email: member.email, name: member.name)
    patch agent_path(@agent), params: { agent: { asks_every_email: "0" } }
    member.destroy!

    sign_in_via_ajent(email: "renamed@example.com", name: "Orchard Owner")
    get agent_permissions_path(@agent)
    assert_select "#approval_changes li", count: 2
    assert_select "#approval_changes li", text: /Off → On.*operator@example\.com/m
    assert_select "#approval_changes li", text: /On → Off.*Deleted person/m
  end

  test "unchanged, invalid, locked and unrelated saves create no history" do
    assert_no_difference -> { @workspace.approval_changes.count } do
      patch agent_path(@agent), params: { agent: { asks_every_email: "0", asks_every_text: "1" } }
      assert_response :see_other
      assert @agent.reload.asks_every_text?

      patch agent_path(@agent), params: { agent: { asks_every_email: "1", name: "" } }
      assert_response :unprocessable_entity
      assert_not @agent.reload.asks_every_email?

      @workspace.update!(asks_every: [ "send_email" ])
      patch agent_path(@agent), params: { agent: { asks_every_email: "0" } }
      assert_redirected_to agent_permissions_path(@agent)
      assert_match "Ask before every send is set", flash[:alert]

      patch workspace_approval_policy_path(@workspace), params: { workspace: { approval_policy: "" } }
      assert_response :see_other
      patch workspace_approval_policy_path(@workspace), params: { workspace: { approval_policy: "ask" } }
      assert_response :unprocessable_entity
      assert_nil @workspace.reload.approval_policy
    end
    get agent_permissions_path(@agent)
    assert_select "#approval_changes li", count: 0
    assert_select "#approval_changes", text: /No recorded changes yet/
  end

  test "a member can read and change agent settings, not the workspace policy or another workspace's agent" do
    outsider = create_user(name: "Outsider")
    other_agent = outsider.agents.sole
    sign_in_via_ajent(subject: "operator-two", email: "operator-two@example.com", name: "Orchard Member")
    member = User.find_by!(oidc_sub: "operator-two") # tenancy-ok: the person the request signed in
    @workspace.memberships.create!(user: member, role: "member")
    patch agent_path(@agent), params: { agent: { asks_every_email: "1" } }
    assert_response :see_other
    assert_equal member, @workspace.approval_changes.sole.changed_by

    assert_no_difference -> { @workspace.approval_changes.count } do
      patch workspace_approval_policy_path(@workspace), params: { workspace: { approval_policy: "everything" } }
      assert_response :not_found
    end
    assert_nil @workspace.reload.approval_policy
    assert_no_difference -> { other_agent.workspace.approval_changes.count } do
      patch agent_path(other_agent), params: { agent: { asks_every_email: "1" } }
      assert_response :not_found
    end

    get agent_permissions_path(@agent)
    assert_select "#approval_changes li", count: 1, text: /Orchard Member/
    sign_in_via_ajent(subject: outsider.oidc_sub, email: outsider.email, name: outsider.name)
    get agent_permissions_path(@agent)
    assert_response :not_found
    assert_select "#approval_changes", count: 0
  end

  test "the page shows just its recent agent and workspace changes, newest first" do
    sibling = @workspace.agents.create!(user: @owner, name: "Hazel", instructions: "Help.", model: Agent.models.first)
    patch agent_path(sibling), params: { agent: { asks_every_email: "1" } }
    assert_response :see_other
    10.times do |n|
      travel_to(@now + n.minutes) do
        patch agent_path(@agent), params: { agent: { asks_every_email: n.even? ? "1" : "0" } }
        assert_response :see_other
      end
    end
    travel_to(@now + 11.minutes) do
      patch workspace_approval_policy_path(@workspace), params: { workspace: { approval_policy: "everything" } }
      assert_response :see_other
    end

    get agent_permissions_path(@agent)
    assert_select "#approval_changes li", count: 10 do |rows|
      assert_match "Install's default → Approve everything", rows.first.text
      assert_match "On → Off", rows[1].text
      assert_equal (@now + 1.minute).iso8601, rows.last.at_css("time")["datetime"]
    end
    get agent_permissions_path(sibling)
    assert_select "#approval_changes li", count: 2
  end

  test "an agent tool call cannot change either approval setting" do
    install_sidecar_settings
    conversation = create_conversation(@agent)
    arguments = { "asks_every_email" => true, "approval_policy" => "everything" }
    payload = invocation_payload(conversation, tool: "change_yourself", arguments: arguments)

    assert_no_difference -> { @workspace.approval_changes.count } do
      post "/agent/invocations", params: payload, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal true, response.parsed_body["isError"]
    end
    assert_not @agent.reload.asks_every_email?
    assert_nil @workspace.reload.approval_policy
  ensure
    remove_sidecar_settings
  end

  private
    def with_public_errors
      env = Rails.application.env_config
      key = "action_dispatch.show_detailed_exceptions"
      previous = env[key]
      env[key] = false
      yield
    ensure
      env[key] = previous
    end
end
