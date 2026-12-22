require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Workspace::RevisionTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "proposer prefers proposed_by_agent over proposed_by and approved_place names the workspace" do
    owner = create_user(name: "Alice", email: "alice@example.test")
    member = create_user(name: "Bob", email: "bob@example.test")
    workspace = Workspace.make(name: "Field", owner: owner)
    agent = owner.start_agent("Scout", workspace: workspace)

    by_agent = workspace.revisions.create!(instructions: "One.", changed_by: owner, proposed_by: member, proposed_by_agent: agent)
    by_member = workspace.revisions.create!(instructions: "Two.", changed_by: owner, proposed_by: member)
    by_owner = workspace.revisions.create!(instructions: "Three.", changed_by: owner)

    assert_equal agent, by_agent.proposer
    assert_equal member, by_member.proposer
    assert_nil by_owner.proposer
    assert_equal [ workspace, workspace ], by_owner.approved_place
  end
end
