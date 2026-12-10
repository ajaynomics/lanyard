require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Agent::AdminViewTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup { @agent = create_user(name: "Bob").agents.sole }

  test "an opening needs who signed in and why" do
    assert_not Agent::AdminView.new(agent: @agent, email: "operator@example.com", reason: " ").valid?
    assert_not Agent::AdminView.new(agent: @agent, email: "", reason: "Support").valid?
    assert Agent::AdminView.create!(agent: @agent, email: "operator@example.com", reason: "Support")
  end

  test "the record outlives the agent" do
    view = Agent::AdminView.create!(agent: @agent, email: "operator@example.com", reason: "Support")
    name = @agent.name
    @agent.destroy!
    assert_nil view.reload.agent_id
    assert_equal name, view.agent_name
  end
end
