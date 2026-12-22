require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A 14-call parallel batch (both codemode details.calls and a turn with a failed
# call) collapses into a single summary row at 390 and 1280 widths, expands on
# click, and always renders any failed call open outside the collapsed group.
class ParallelToolCallsTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    mock_ajent_auth
    visit "/auth/ajent/callback"
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.user.update!(show_work: true)
    @conversation = create_conversation(@agent, durable_id: "44")
    stub_request(:get, "#{SIDECAR}/v1/conversations/44").with(query: hash_including({}))
      .to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/44/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: 0, more: false }.to_json)

    # 14 alternating Linear calls inside one codemode run.
    nested_calls = 14.times.map do |i|
      name = i.even? && i < 12 ? "mcp__linear__list_issues" : "mcp__linear__get_issue"
      { "callId" => "c#{i + 1}", "name" => name, "status" => "done", "arguments" => { "issue" => "ENG-#{i + 1}" } }
    end
    @conversation.messages.create!(entry_key: "e-cm", entry_id: 1, role: "assistant", content: "",
      tool_calls: [ { "id" => "toolu_cm14", "name" => "codemode", "arguments" => { "code" => "await Promise.all(ids.map(id => tools.mcp__linear__get_issue({ id })))" } } ])
    @conversation.messages.create!(entry_key: "e-cm-r", entry_id: 2, role: "toolResult", tool_call_id: "toolu_cm14",
      tool_name: "codemode", content: "ok", calls: nested_calls, call_count: nested_calls.size)

    # 14 top-level calls where call 14 failed.
    top_calls = 14.times.map { |i| { "id" => "call_top_#{i + 1}", "name" => "mcp__linear__get_issue", "arguments" => { "id" => "TOP-#{i + 1}" } } }
    top_calls.each_with_index do |call, i|
      failed = i == 13
      @conversation.invocations.create!(task_id: "9", call_id: call["id"], tool_name: call["name"],
        arguments: call["arguments"], digest: "top-#{i}", state: failed ? "failed" : "succeeded",
        result: (failed ? nil : { "ok" => true }), error: (failed ? "Linear rate limit exceeded" : nil),
        expires_at: 1.hour.from_now)
    end
    @conversation.messages.create!(entry_key: "e-top", entry_id: 3, role: "assistant", content: "Checked the issues.",
      tool_calls: top_calls)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "14-call batches collapse into one summary row, expand on click, and keep failed calls open at 390 and 1280" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit conversation_path(@conversation)

      # 1. Codemode 14-call batch is collapsed to one summary row.
      codemode_calls = "##{Invocation.dom_target('toolu_cm14')}_calls"
      within codemode_calls do
        summary = find("details.tool-call-group:not([open]) > summary", text: "Ran list issues (linear) ×6, get issue (linear) ×8")
        assert_no_selector "details.tool-call-group .tool-call", visible: true
        summary.click
        assert_selector "details.tool-call-group[open]"
        assert_selector "details.tool-call-group .tool-call", count: 14, visible: true
      end

      # 2. Top-level 14-call batch collapses the 13 succeeded calls and leaves the failed call open and visible.
      assert_selector "details.tool-call-group:not([open]) > summary", text: "Ran get issue (linear) ×13"
      assert_selector "##{Invocation.dom_target('call_top_14')} details.ui-trace[data-status=error][open]"
      assert_text "Failed to run get issue (linear)"
      assert_text "Linear rate limit exceeded"
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  # One turn with two parallel tool calls, collapsed and then expanded, at 390 and 1280,
  # saved in tmp/screenshots, which CI keeps after the run. Made-up fixtures only.
  test "a turn with two parallel tool calls, collapsed and expanded, saved as screenshots at 390 and 1280" do
    conversation = create_conversation(@agent, durable_id: "45")
    stub_request(:get, "#{SIDECAR}/v1/conversations/45").with(query: hash_including({}))
      .to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/45/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: 0, more: false }.to_json)
    calls = 2.times.map { |i| { "id" => "call_pair_#{i + 1}", "name" => "mcp__linear__get_issue", "arguments" => { "id" => "PAIR-#{i + 1}" } } }
    calls.each_with_index do |call, i|
      conversation.invocations.create!(task_id: "10", call_id: call["id"], tool_name: call["name"], arguments: call["arguments"],
        digest: "pair-#{i}", state: "succeeded", result: { "ok" => true }, expires_at: 1.hour.from_now)
    end
    conversation.messages.create!(entry_key: "e-pair", entry_id: 1, role: "assistant", content: "Checked both issues.", tool_calls: calls)

    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit conversation_path(conversation)
      summary = find("details.tool-call-group:not([open]) > summary", text: "Ran get issue (linear) ×2")
      page.save_screenshot(Rails.root.join("tmp/screenshots/parallel-calls-#{width}-collapsed.png").to_s)
      summary.click
      assert_selector "details.tool-call-group[open] .tool-call", count: 2, visible: true
      page.save_screenshot(Rails.root.join("tmp/screenshots/parallel-calls-#{width}-expanded.png").to_s)
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
