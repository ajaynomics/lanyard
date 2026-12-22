require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Agent::PermissionsSummaryTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "summarises policy, labels, and paused permission reasons" do
    user = create_user(name: "Alice")
    agent = user.personal_workspace.agents.sole

    summary = Agent::PermissionsSummary.new(agent)
    assert_equal agent.approvals.name, summary.policy.name
    assert_includes [ "Its workspace", "This install" ], summary.whose

    change_permission = agent.permissions.build(tool_name: "change_yourself")
    assert_match(/own-instruction approval is set separately/, summary.paused_note(change_permission))

    regular_permission = agent.permissions.build(tool_name: "remember")
    assert_nil summary.paused_note(regular_permission)
  end
end
