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

  test "a message in its thread refreshes it for admins while an opening lasts, and only then" do
    conversation = @agent.conversation
    say = ->(n) { conversation.messages.create!(entry_key: "m#{n}", entry_id: n, role: "assistant", content: "Reply #{n}") }
    refreshes = ->(n) { capture_turbo_stream_broadcasts([ conversation, :admin ]) { say.(n) }.size }
    assert_equal 0, refreshes.(1)

    Agent::AdminView.create!(agent: @agent, email: "operator@example.com", reason: "Support")
    assert_equal 1, refreshes.(2)
    # An entry the thread doesn't show (Message::SHOWN) changes nothing an admin sees.
    hidden = capture_turbo_stream_broadcasts([ conversation, :admin ]) do
      conversation.messages.create!(entry_key: "m-custom", entry_id: 20, role: "custom", content: "Kept, not shown")
    end
    assert_equal 0, hidden.size
    travel Agent::AdminView::OPEN_FOR + 1.second
    assert_equal 0, refreshes.(3)
  end

  test "the record outlives the agent" do
    view = Agent::AdminView.create!(agent: @agent, email: "operator@example.com", reason: "Support")
    name = @agent.name
    @agent.destroy!
    assert_nil view.reload.agent_id
    assert_equal name, view.agent_name
  end
end
