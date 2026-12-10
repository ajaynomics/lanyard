require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A reply that failed, or ended with only its thinking, used to leave nothing
# in the thread once the next message cleared the status that explained it.
class UnansweredReplyTest < ActionView::TestCase
  include AgentTestHelper

  setup do
    @conversation = create_conversation(create_user.agents.sole)
  end

  test "a reply that failed says so" do
    render partial: "messages/message", locals: { message: reply(error: true) }
    assert_includes rendered, "This reply failed."
  end

  test "a reply that ended with only its thinking says it had no words" do
    render partial: "messages/message", locals: { message: reply(thinking: "Looking at the message") }
    assert_includes rendered, "This reply ended without any words."
  end

  test "a reply with words, or one that was stopped, says nothing of the kind" do
    render partial: "messages/message", locals: { message: reply(content: "Hi there", thinking: "Greet them") }
    assert_no_match "This reply", rendered
    render partial: "messages/message", locals: { message: reply }
    assert_empty rendered.strip
  end

  test "the sidecar's failed reply is kept as an error" do
    @conversation.send(:record_entry, { "id" => "15", "entryId" => 15, "role" => "assistant", "content" => "", "isError" => true })
    assert @conversation.messages.find_by!(entry_key: "15").error
  end

  private
    def reply(**attributes)
      @next = (@next || 0) + 1
      @conversation.messages.create!(entry_key: "reply-#{@next}", entry_id: @next, role: "assistant", content: "", **attributes)
    end
end
