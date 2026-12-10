require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# Live on a live install, 7 Dec 2026: a self-serve assistant told her owner "card 113", a number the owner never sees.
# The tool result keeps the card's id, which withdraw_card needs; her standing instructions say how to name it.
class Agent::CardNumberNoteTest < ActiveSupport::TestCase
  include AgentTestHelper

  LINE = "Never tell the owner a card’s number; call it the card on their screen."

  setup { @agent = create_user.agents.sole }

  test "a self-serve agent never tells the owner a card's number" do
    @agent.workspace.update!(self_serve: true)
    assert_includes @agent.reload.definition([])[:instructions], LINE
  end

  test "an agent outside a self-serve workspace has no such line" do
    assert_not @agent.workspace.self_serve?
    assert_not_includes @agent.reload.definition([])[:instructions], "card’s number"
  end
end
