require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Live broadcasts run in the job role's one process on every synced message and
# usage update. Loading every historical Invocation or Helper row on a long-lived
# thread allocates O(N) decrypted records per broadcast and drives the job
# process past MemoryWatchdog::LIMIT_MB.
class BroadcastAllocationTest < ActiveSupport::TestCase
  include AgentTestHelper
  setup do
    @user = create_user
    @agent = @user.agents.sole
    @conversation = create_conversation(@agent)
  end

  test "broadcasting a message with no tool calls instantiates no historical invocations" do
    seed_invocations(30)

    loaded = instantiated_count("Invocation") do
      @conversation.messages.create!(entry_key: "u1", entry_id: 1, role: "user", content: "Hello")
    end

    assert_equal 0, loaded, "a plain message broadcast must not load historical invocations"
  end

  test "broadcasting a tool call and its fill_in loads only invocations rooted at that call" do
    seed_invocations(30)
    nested = @conversation.invocations.create!(task_id: "t-live", call_id: "call_live/c1", tool_name: "send_email",
      arguments: { "to" => "maya@example.test" }, digest: "d-live", state: "succeeded", result: { "ok" => true })

    call = { "id" => "call_live", "name" => "bash", "arguments" => { "command" => "ls" } }
    reply_loaded = instantiated_count("Invocation") do
      @conversation.messages.create!(entry_key: "a1", entry_id: 1, role: "assistant", content: "Running.", tool_calls: [ call ])
    end
    assert_equal 1, reply_loaded, "reply broadcast must load only invocations for its own call roots"

    streams = nil
    fill_loaded = instantiated_count("Invocation") do
      streams = capture_turbo_stream_broadcasts(@conversation) do
        @conversation.messages.create!(entry_key: "r1", entry_id: 2, role: "toolResult", tool_name: "bash",
          tool_call_id: "call_live", content: "done")
      end
    end
    assert_equal 1, fill_loaded, "fill_in broadcast must load only invocations for that call's root"
    assert streams.any? { it.to_html.include?(nested.dom_target) }, "the nested invocation still renders in the tool call"
  end

  test "status line cost sums helper usage without instantiating Helper records" do
    20.times do |i|
      @conversation.helpers.create!(call_id: "h_#{i}", task: "Task #{i}", state: "done",
        answer: "Answer #{i}", usage: { "cost" => 0.25 })
    end

    cost = nil
    loaded = instantiated_count("Helper") do
      cost = Conversation::StatusLine.new(@conversation.reload).cost
    end

    assert_in_delta 5.0, cost, 0.0001
    assert_equal 0, loaded, "status line cost must not load full encrypted Helper rows"
  end

  private
    def seed_invocations(count)
      count.times do |i|
        @conversation.invocations.create!(task_id: "t-#{i}", call_id: "old_#{i}", tool_name: "bash",
          arguments: { "command" => "echo #{i}" }, digest: "d-#{i}", state: "succeeded",
          result: { "output" => "x" * 1024 })
      end
    end

    def instantiated_count(class_name)
      total = 0
      callback = ->(*, payload) { total += payload[:record_count].to_i if payload[:class_name] == class_name }
      ActiveSupport::Notifications.subscribed(callback, "instantiation.active_record") { yield }
      total
    end
end
