require "test_helper"
require_relative "../../../test_helpers/agent_test_helper"

class Agent::VoiceCall::GroundingPromptTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "only a matched voice prompt with a relay sends requests to the main chat" do
    agent = create_user.agents.sole
    agent.conversation.messages.create!(entry_id: 1, entry_key: "1", role: "summary", content: "<summary>Old schedule recap.</summary>")
    caller = Agent::VoiceCall::Caller.new(:verified, agent.workspace.owner_membership)
    delegation = Agent::VoiceCall::Relay.delegation("fixture")
    prompt = Agent::VoicePrompt.new(agent, caller:, delegation:).to_s
    assert_includes prompt, "Old schedule recap."
    assert_match(/Use ask_agent for every request/, prompt)
    assert_match(/Never bypass the agent's normal approvals/, prompt)
    assert_match(/say so plainly/, prompt)

    [ [ Agent::VoiceCall::Caller.new, delegation ], [ caller, nil ] ].each do |who, offered|
      unavailable = Agent::VoicePrompt.new(agent, caller: who, delegation: offered).to_s
      assert_includes unavailable, "No tools are available on this call"
      assert_not_includes unavailable, "ask_agent"
    end
  end

  test "delegation relays the answer, including when it is unavailable, instead of filling gaps" do
    responses = Agent::VoiceCall::Relay.delegation("fixture").fetch(:responses)
    assert_equal [ "ask_agent" ], responses.fetch(:tools).pluck(:name)
    assert_match(/call ask_agent once with the caller's words/, responses.fetch(:instructions))
    assert_match(/If the answer is unavailable, say so plainly instead of guessing/, responses.fetch(:instructions))
  end
end
