require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Consecutive tool calls from one turn or a codemode run collapse into one summary
# row showing counts per tool; any failed call stays outside and open.
class ToolCallGroupTest < ActionView::TestCase
  include AgentTestHelper

  setup do
    @conversation = create_conversation(create_user.agents.sole)
  end

  test "consecutive top-level calls in one turn collapse into one summary row" do
    calls = 14.times.map do |i|
      name = i < 8 ? "mcp__linear__get_issue" : "mcp__linear__list_issues"
      { "id" => "call_#{i}", "name" => name, "arguments" => { "id" => "ISS-#{i}" } }
    end
    calls.each_with_index do |call, i|
      @conversation.invocations.create!(task_id: "7", call_id: call["id"], tool_name: call["name"],
        arguments: call["arguments"], digest: "d-#{i}", state: "succeeded", result: { "ok" => true }, expires_at: 1.hour.from_now)
    end
    message = reply(tool_calls: calls)

    render partial: "messages/message", locals: { message: }

    assert_select "details.ui-trace.tool-call-group.work:not([open])", count: 1
    assert_select "details.tool-call-group > summary", text: "Ran get issue (linear) ×8, list issues (linear) ×6"
    assert_select "details.tool-call-group .tool-call", count: 14
  end

  test "a codemode run's 14 nested details.calls collapse into one summary row" do
    nested_calls = 14.times.map do |i|
      name = i.even? && i < 12 ? "mcp__linear__list_issues" : "mcp__linear__get_issue"
      { "callId" => "c#{i + 1}", "name" => name, "status" => "done", "arguments" => { "id" => "ISS-#{i}" } }
    end
    message = reply(tool_calls: [ { "id" => "toolu_cm", "name" => "codemode", "arguments" => { "code" => "Promise.all([])" } } ])
    @conversation.messages.create!(entry_key: "r-cm", entry_id: 90, role: "toolResult", tool_call_id: "toolu_cm",
      tool_name: "codemode", content: "done", calls: nested_calls, call_count: nested_calls.size)

    render partial: "messages/message", locals: { message: }

    assert_select "##{Invocation.dom_target('toolu_cm')}_calls details.ui-trace.tool-call-group.work:not([open])", count: 1
    assert_select "##{Invocation.dom_target('toolu_cm')}_calls details.tool-call-group > summary",
      text: "Ran list issues (linear) ×6, get issue (linear) ×8"
    assert_select "##{Invocation.dom_target('toolu_cm')}_calls details.tool-call-group .tool-call", count: 14
  end

  test "a failed nested call stays outside the collapsed group and renders open" do
    nested_calls = 13.times.map { |i| { "callId" => "c#{i + 1}", "name" => "mcp__linear__get_issue", "status" => "done" } } +
      [ { "callId" => "c14", "name" => "mcp__linear__get_issue", "status" => "failed", "output" => "Linear rate limit exceeded" } ]
    message = reply(tool_calls: [ { "id" => "toolu_cm_err", "name" => "codemode", "arguments" => { "code" => "Promise.all([])" } } ])
    @conversation.messages.create!(entry_key: "r-cm-err", entry_id: 91, role: "toolResult", tool_call_id: "toolu_cm_err",
      tool_name: "codemode", content: "partial", calls: nested_calls, call_count: nested_calls.size)

    render partial: "messages/message", locals: { message: }

    assert_select "##{Invocation.dom_target('toolu_cm_err')}_calls details.tool-call-group:not([open]) > summary",
      text: "Ran get issue (linear) ×13"
    assert_select "##{Invocation.dom_target('toolu_cm_err')}_calls > .tool-call > details.ui-trace[data-status=error][open]",
      text: /Failed to run get issue \(linear\).*Linear rate limit exceeded/m
  end

  test "a single call is not wrapped in a group; running groups say Running and are not work" do
    one = reply(tool_calls: [ { "id" => "call_one", "name" => "mcp__linear__get_issue", "arguments" => {} } ])
    @conversation.invocations.create!(task_id: "7", call_id: "call_one", tool_name: "mcp__linear__get_issue",
      arguments: {}, digest: "d-one", state: "succeeded", result: { "ok" => true }, expires_at: 1.hour.from_now)
    render partial: "messages/message", locals: { message: one }
    assert_select "details.tool-call-group", count: 0

    running_calls = 3.times.map { |i| { "id" => "call_r#{i}", "name" => "mcp__linear__get_issue", "arguments" => {} } }
    running_calls.each_with_index do |call, i|
      @conversation.invocations.create!(task_id: "7", call_id: call["id"], tool_name: call["name"],
        arguments: {}, digest: "d-r#{i}", state: i == 2 ? "running" : "succeeded", expires_at: 1.hour.from_now)
    end
    running_message = reply(tool_calls: running_calls)
    render partial: "messages/message", locals: { message: running_message }

    assert_select "details.ui-trace.tool-call-group[data-status=running]:not(.work):not([open]) > summary",
      text: "Running get issue (linear) ×3…"
  end

  private
    def reply(**attributes)
      @next = (@next || 0) + 1
      @conversation.messages.create!(entry_key: "m-#{@next}", entry_id: @next, role: "assistant", content: "", **attributes)
    end
end
