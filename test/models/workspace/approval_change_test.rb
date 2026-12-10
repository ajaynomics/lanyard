require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Workspace::ApprovalChangeTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @owner = create_user
    @workspace = Workspace.make(name: "Orchard", owner: @owner)
    @agent = @workspace.agents.create!(user: @owner, name: "Juniper", instructions: "Help.", model: Agent.models.first)
  end

  test "a failed event insert rolls back each setting and any other attributes in the save" do
    missing_actor = User.new(email: "not-a-signed-in-person@example.com")
    assert_no_difference -> { @workspace.approval_changes.count } do
      assert_raises ActiveRecord::RecordInvalid do
        Workspace::ApprovalChange.save_agent_settings(@agent, { asks_every_email: true, title: "Gardener" },
          by: missing_actor, email: missing_actor.email)
      end
      assert_raises ActiveRecord::RecordInvalid do
        Workspace::ApprovalChange.save_workspace_policy(@workspace, { approval_policy: "others" }, by: missing_actor, email: missing_actor.email)
      end
    end
    assert_not @agent.reload.asks_every_email?
    assert_nil @agent.title
    assert_nil @workspace.reload.approval_policy
  end

  test "the record accepts only its two real settings, in their workspace, with actual value changes" do
    attributes = { changed_by: @owner, agent: @agent, field: "asks_every_email", old_value: "false", new_value: "true" }
    assert @workspace.approval_changes.build(**attributes).valid?
    assert_not @workspace.approval_changes.build(**attributes.merge(field: "instructions")).valid?
    assert_not @workspace.approval_changes.build(**attributes.merge(new_value: "false")).valid?
    assert_not @workspace.approval_changes.build(**attributes.merge(new_value: "on")).valid?
    assert_not @workspace.approval_changes.build(**attributes.merge(new_value: nil)).valid?
    assert_not @workspace.approval_changes.build(**attributes.merge(agent: nil)).valid?
    assert_not @owner.personal_workspace.approval_changes.build(**attributes).valid?

    policy = { changed_by: @owner, field: "approval_policy", old_value: "others", new_value: nil }
    assert @workspace.approval_changes.build(**policy).valid?
    assert_not @workspace.approval_changes.build(**policy.merge(agent: @agent)).valid?
    assert_not @workspace.approval_changes.build(**policy.merge(old_value: "allow")).valid?
    assert_not @workspace.approval_changes.build(**policy.merge(changed_by: nil)).valid?
  end

  test "the workspace keeps its record when an agent moves and a stale editor cannot write there" do
    assert Workspace::ApprovalChange.save_agent_settings(@agent, { asks_every_email: true }, by: @owner, email: @owner.email)
    stale = @workspace.agents.find(@agent.id)
    assert @agent.move_to(@owner.personal_workspace, by: @owner), @agent.errors.full_messages.to_sentence

    assert_equal "true", @workspace.approval_changes.sole.new_value
    assert_empty @agent.workspace.approval_changes.recent_for(@agent)
    assert_raises ActiveRecord::RecordNotFound do
      Workspace::ApprovalChange.save_agent_settings(stale, { asks_every_email: false }, by: @owner, email: @owner.email)
    end
    assert @agent.reload.asks_every_email?
    assert_equal 1, @workspace.approval_changes.count
    assert_empty @agent.workspace.approval_changes
  end

  test "the database alone removes a deleted agent's history, leaving the workspace policy history" do
    @workspace.agents.insert!({ user_id: @owner.id, name: "Bare test agent", instructions: "Help.",
      model: Agent.models.first, email_name: "bare-audit-test" })
    bare = @workspace.agents.find_by!(email_name: "bare-audit-test")
    assert Workspace::ApprovalChange.save_agent_settings(bare, { asks_every_email: true }, by: @owner, email: @owner.email)
    assert Workspace::ApprovalChange.save_workspace_policy(@workspace, { approval_policy: "others" }, by: @owner, email: @owner.email)
    assert_equal 2, @workspace.approval_changes.count

    assert_equal 1, @workspace.agents.where(id: bare.id).delete_all

    assert_equal "approval_policy", @workspace.approval_changes.sole.field
    assert @workspace.agents.exists?(@agent.id)
  end

  test "inheriting the install again is recorded as a blank choice, not today's install policy" do
    @workspace.update!(approval_policy: "others")
    assert Workspace::ApprovalChange.save_workspace_policy(@workspace, { approval_policy: "" }, by: @owner, email: @owner.email)

    change = @workspace.approval_changes.sole
    assert_equal "others", change.old_value
    assert_nil change.new_value
    assert_nil change.alias_email
    assert_equal [ "Ask before what reaches other people", "Install's default" ], change.value_labels
  end
end
