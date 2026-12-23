require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Show assistant work (users.show_work): one broadcast draws a thread for every member, so the thread marks
# the work (`.work`), and the page hides it for a person who has the switch off ([data-show-work=false]).
# What she needs is never marked: the words, cards, the checklist, a helper's line, the typing dots, "This reply
# failed." and an approved action that didn't happen.
class ShowWorkTest < ActionView::TestCase
  include AgentTestHelper

  setup do
    @conversation = create_conversation(create_user.agents.sole)
  end

  test "thinking is work; the reply's words and This reply failed. are not" do
    render partial: "messages/message", locals: { message: reply(content: "Here it is.", thinking: "Find the file") }
    assert_select "details.ui-reasoning.work", text: /Find the file/
    assert_select ".work .ui-bubble", count: 0
    assert_select ".ui-bubble", text: /Here it is\./

    render partial: "messages/message", locals: { message: reply(error: true) }
    assert_select ".message__unanswered", text: "This reply failed."
    assert_select ".work .message__unanswered", count: 0
  end

  test "a done call's step is work, the computer's own and the ledger's; a card is not" do
    done = reply(tool_calls: [ { "id" => "call_bash", "name" => "bash", "arguments" => { "command" => "ls" } } ])
    @conversation.messages.create!(entry_key: "result", entry_id: 90, role: "toolResult", tool_call_id: "call_bash", tool_name: "bash", content: "a.txt")
    render partial: "messages/message", locals: { message: done }
    assert_select ".ui-trace.work", text: /\ARan /

    ran = invocation("forget_note", "succeeded")
    render partial: "invocations/invocation", locals: { invocation: ran }
    assert_select ".ui-trace.work"

    card = invocation("forget_note", "awaiting_person") # asks :approval; send_text needs a number this agent has not
    render partial: "invocations/invocation", locals: { invocation: card }
    assert_select ".approval"
    assert_select ".work", count: 0
  end

  # While it runs the typing dots say it is at it (conversations/_live): its input and output are hers only if she asks.
  test "a running step is work, with what it prints: the computer's own, a script's, and the ledger's" do
    running = reply(tool_calls: [ { "id" => "call_bash", "name" => "bash", "arguments" => { "command" => "ls /secret" } } ])
    render partial: "messages/message", locals: { message: running }
    assert_select ".ui-trace.work[data-status=running]", text: /\ARunning /
    assert_select ".tool-call__output.work", count: 1

    render partial: "messages/tool_output", locals: { call_id: "call_bash", output: "line 1" }
    assert_select ".tool-call__output.work .ui-code", text: /line 1/

    render partial: "messages/live_tool_call", locals: { tool: { "callId" => "toolu_s/c1", "name" => "bash", "status" => "running", "output" => "line 1" } }
    assert_select ".tool-call > :not(.work)", count: 0

    render partial: "invocations/invocation", locals: { invocation: invocation("forget_note", "running") }
    assert_select ".tool-call > .ui-trace.work[data-status=running]"
  end

  test "a step still waiting on a person when its time ran out is not work" do
    waited = invocation("forget_note", "awaiting_person")
    waited.update_columns(expires_at: 1.hour.ago)
    render partial: "invocations/trace", locals: { invocation: waited, name: "forget note" }
    assert_select ".ui-trace", text: /Waited too long/
    assert_select ".work", count: 0
  end

  test "a helper's line, its count so far and its Cancel are not work; the steps it took are" do
    render partial: "messages/tool_output", locals: { call_id: "toolu_h", count: 3 }
    assert_select ".tool-call__output:not(.work) .tool-call__progress", "3 calls so far"

    helper = @conversation.helpers.create!(call_id: "toolu_h", task: "Find a hotel", state: "running",
      calls: [ { "callId" => "c1", "name" => "bash", "arguments" => {}, "status" => "running" } ])
    render partial: "helpers/helper", locals: { helper: }
    assert_select ".helper > .ui-trace:not(.work) > summary", text: /Helper working on: Find a hotel/
    assert_select ".work button", count: 0
    assert_select "button", text: /Cancel/
    assert_select ".helper .tool-call > .ui-trace.work"
  end

  test "a picture a tool looked at is work, in its call's place and on its own; one the person sent is not" do
    looked = reply(tool_calls: [ { "id" => "call_shot", "name" => "screenshot", "arguments" => {} } ])
    result = @conversation.messages.create!(entry_key: "shot", entry_id: 90, role: "toolResult", tool_call_id: "call_shot", tool_name: "screenshot", content: "")
    result.images.attach(picture)
    render partial: "messages/message", locals: { message: looked }
    assert_select ".ui-images.work", count: 1

    # Its call is on no reply here, so it shows on its own.
    alone = @conversation.messages.create!(entry_key: "alone", entry_id: 92, role: "toolResult", tool_call_id: "call_gone", tool_name: "screenshot", content: "")
    alone.images.attach(picture)
    render partial: "messages/message", locals: { message: alone }
    assert_select ".ui-message.work[data-role=tool] .ui-images", count: 1

    sent = @conversation.messages.create!(entry_key: "sent", entry_id: 91, role: "user", content: "Look")
    sent.images.attach(picture)
    render partial: "messages/message", locals: { message: sent }
    assert_select ".ui-images", count: 1
    assert_select ".work", count: 0
  end

  test "an approved action that failed says so outside the work, for an ordinary owner and a self-serve one" do
    failed = invocation("forget_note", "failed", approved: true, error: "The note store refused it.")
    assert failed.failed_after_approval?
    render partial: "invocations/invocation", locals: { invocation: failed }
    assert_select "[role=alert]", text: /Didn’t work: The note store refused it\./
    assert_select ".work [role=alert]", count: 0

    @conversation.agent.workspace.update!(self_serve: true)
    render partial: "invocations/invocation", locals: { invocation: failed.reload }
    assert_select ".approval [role=alert]"
    assert_select ".work .approval", count: 0
  end

  # A declined card is the owner's own decision, not work, so it shows with the switch off.
  test "a declined action is not work, for a self-serve owner (You said no) and an ordinary one" do
    declined = invocation("send_text", "denied")
    render partial: "invocations/invocation", locals: { invocation: declined }
    assert_select ".ui-trace", text: /Declined /
    assert_select ".work", count: 0

    @conversation.agent.workspace.update!(self_serve: true)
    render partial: "invocations/invocation", locals: { invocation: declined.reload }
    assert_select ".ui-trace", text: /You said no/
    assert_select ".work", count: 0
  end

  test "live thinking: its words are work, and with them hidden Thinking… still shows" do
    render partial: "conversations/live", locals: { conversation: @conversation, thinking: "Hmm", tail: "" }
    assert_select "details.ui-reasoning.work", text: /Hmm/
    assert_select ".work-off", text: "Thinking…"
    assert_select ".work .work-off", count: 0

    render partial: "conversations/live", locals: { conversation: @conversation, thinking: "Hmm", tail: "The answer" }
    assert_select ".work-off", count: 0, text: "Thinking…"
  end

  test "the stylesheet hides the work, and shows Thinking… in its place, only for a person with the switch off" do
    css = Rails.root.join("app/assets/stylesheets/components.css").read
    assert_match(/^\s*\.work-off \{ display: none; \}/, css)
    assert_match(/^\s*\[data-show-work="false"\] \.work \{ display: none; \}/, css)
    assert_match(/^\s*\[data-show-work="false"\] \.work-off \{ display: inline; \}/, css)
  end

  private
    def picture = { io: StringIO.new("synthetic picture"), filename: "shot.png", content_type: "image/png" }

    def reply(**attributes)
      @next = (@next || 0) + 1
      @conversation.messages.create!(entry_key: "reply-#{@next}", entry_id: @next, role: "assistant", content: "", **attributes)
    end

    def invocation(tool, state, approved: false, error: nil)
      @conversation.invocations.create!(task_id: "7", call_id: "toolu_#{tool}_#{state}", tool_name: tool, arguments: { "key" => "k" },
        digest: "#{tool}-#{state}", state: state, error: error, expires_at: 1.hour.from_now).tap do
        it.create_approval!(decided_by: @conversation.agent.user, decision: "approve") if approved
      end
    end
end
