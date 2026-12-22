require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Workspace::ProposalTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "withdrawable_by? allows only the proposer and the workspace owner" do
    owner = create_user(name: "Alice", email: "alice@example.test")
    proposer = create_user(name: "Bob", email: "bob@example.test")
    other_member = create_user(name: "Cara", email: "cara@example.test")
    outsider = create_user(name: "Dan", email: "dan@example.test")

    workspace = Workspace.make(name: "Field", owner: owner)
    workspace.memberships.create!(user: proposer, role: "member")
    workspace.memberships.create!(user: other_member, role: "member")
    proposal = workspace.proposals.create!(proposed_by: proposer, instructions: "Always confirm dates.")

    assert proposal.withdrawable_by?(proposer)
    assert proposal.withdrawable_by?(owner)
    assert_not proposal.withdrawable_by?(other_member)
    assert_not proposal.withdrawable_by?(outsider)
    assert_not proposal.withdrawable_by?(nil)
  end
end
