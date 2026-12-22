require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Show assistant work (users.show_work): one broadcast draws a thread for every member, so the thread marks
# the work (`.work`), and the page hides it for a person who has the switch off ([data-show-work=false]).
# What she needs is never marked: the words, cards, the steps, the typing dots, "This reply failed." and an
# approved action that didn't happen.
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
