require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A thread as someone new sees it, Show assistant work off (users.show_work): the words and what needs her, with no
# trace of the steps, not even an empty row where a reply was only steps.
class HiddenWorkTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    mock_ajent_auth
    visit "/auth/ajent/callback"
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @conversation = create_conversation(@agent, durable_id: "46")
    stub_request(:get, "#{SIDECAR}/v1/conversations/46").with(query: hash_including({}))
      .to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/46/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: 0, more: false }.to_json)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "replies made only of steps leave no row, done, running or grouped, and come back with the switch on" do
    say "user", "Which fare is best?"
    done = steps("bash")
    @conversation.messages.create!(entry_key: "r-1", entry_id: 90, role: "toolResult", tool_call_id: call_id(done), tool_name: "bash", content: "fares.csv")
    thought = say("assistant", "", thinking: "Compare them", tool_calls: [ { "id" => "steps", "name" => Message::STEPS_TOOL, "arguments" => {} } ])
    running = steps("bash")
    grouped = steps("forget_note", "forget_note", state: "running")
    answer = say("assistant", "The morning one.")

    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit conversation_path(@conversation)
      assert_selector row(answer), text: "The morning one."
      [ done, thought, running, grouped ].each { assert_no_selector row(it) }
      assert_no_text(/Ran |Running |fares\.csv/)
      # As far below her words as an answer with nothing between them: the thread's own gap, once.
      above, thread = gaps(answer)
      assert_equal thread, above
    end

    @agent.user.update!(show_work: true)
    visit conversation_path(@conversation)
    [ done, thought, running, grouped ].each { assert_selector row(it) }
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  test "a reply with a card, or an allowed action that failed, keeps its row, though its steps are hidden" do
    asking = steps("bash", "forget_note", state: "awaiting_person")
    failed = steps("forget_note", state: "failed", error: "The note store refused it.")
    @conversation.invocations.find_by!(call_id: call_id(failed)).create_approval!(decided_by: @agent.user, decision: "approve")

    visit conversation_path(@conversation)

    assert_selector "#{row(asking)} .approval"
    assert_selector "#{row(failed)} [role=alert]", text: "The note store refused it."
    assert_no_text(/Running bash|Failed to run/)
  end

  # Two calls drawn as one running row can still turn into a card or a document, which arrives in the row's place.
  test "a row of running steps shows as soon as something in it needs her" do
    grouped = steps("forget_note", "forget_note", state: "running")
    visit conversation_path(@conversation)
    assert_selector "#{row(grouped)} .tool-call-group", visible: :hidden
    assert_no_selector row(grouped)

    page.execute_script("document.querySelector(arguments[0]).innerHTML = '<div class=approval>Allow it?</div>'", "#{row(grouped)} .tool-call-group .tool-call")

    assert_selector "#{row(grouped)} .tool-call-group > summary"
    find("#{row(grouped)} .tool-call-group > summary").click
    assert_selector "#{row(grouped)} .approval", text: "Allow it?"
  end

  # What a person sees, not only what the page holds: nothing hides it, as it happens or on a reload.
  test "an answer that is stopped or fails after steps alone says so, with the work shown or hidden" do
    @conversation.update_columns(status: "running", execution_status: "running")
    say "user", "Which fare is best?"
    steps("forget_note")
    seq = 0

    { "aborted" => [ "cancelled", "this answer was cut short" ], "request_timeout" => [ "error", "the model sent nothing for five minutes" ] }.each do |reason, (status, words)|
      [ true, false ].each do |shown|
        @agent.user.update!(show_work: shown)
        sidecar_says status: "running"
        @conversation.reload.receive_frame(seq: seq += 1, busy: true, tail: "", failure: nil)
        visit conversation_path(@conversation)
        wait_for_live_updates
        assert_no_text words

        sidecar_says status: status, failure: { reason: }
        @conversation.reload.receive_frame(seq: seq += 1, busy: false, tail: "", failure: reason)
        assert_selector ".chat__status-text", text: words
        refresh
        assert_selector ".chat__status-text", text: words
      end
    end
  end

  private
    def sidecar_says(**state)
      stub_request(:get, "#{SIDECAR}/v1/conversations/46").with(query: hash_including({})).to_return(body: { pendingInputs: [], **state }.to_json)
    end

    def say(role, content, **attributes)
      @entry = (@entry || 0) + 1
      @conversation.messages.create!(entry_key: "e-#{@entry}", entry_id: @entry, role:, content:, **attributes)
    end

    # A reply of these calls and nothing else: the agent's own tools as ledger rows in `state`, bash the computer's.
    def steps(*names, state: "succeeded", error: nil)
      calls = names.map.with_index { |name, index| { "id" => "toolu_#{@entry.to_i + 1}_#{index}", "name" => name, "arguments" => { "key" => "k#{index}" } } }
      calls.reject { it["name"] == "bash" }.each do |call|
        @conversation.invocations.create!(task_id: "7", call_id: call["id"], tool_name: call["name"], arguments: call["arguments"],
          digest: call["id"], state:, error:, expires_at: 1.hour.from_now)
      end
      say("assistant", "", tool_calls: calls)
    end

    def call_id(message) = message.tool_calls.first["id"]
    def row(message) = "##{ActionView::RecordIdentifier.dom_id(message)}"

    def gaps(message)
      page.evaluate_script(<<~JS, row(message))
        (() => {
          const row = document.querySelector(arguments[0])
          const above = [...row.parentElement.children].filter(other => other.offsetHeight && other.compareDocumentPosition(row) & 4).pop()
          return [ Math.round(row.getBoundingClientRect().top - above.getBoundingClientRect().bottom), Math.round(parseFloat(getComputedStyle(row.parentElement).rowGap)) ]
        })()
      JS
    end
end
