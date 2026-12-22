require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/email_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# One turn can take in several of her people's messages at once. Her answer
# goes back on each one's own channel (Conversation#answer_back): acn.test,
# Dec 2026, a text and two emails in one turn had only one of them answered.
class Conversation::BatchedAnswerBackTest < ActiveSupport::TestCase
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  CELL = "6045550199"
  MAIL = "alice@example.com"

  setup do
    ActionMailer::Base.deliveries.clear
    install_email_settings
    install_voipms_settings
    @agent = create_user(name: "Alice").agents.sole
    @agent.update!(phone_number: "6475550123")
    @agent.workspace.memberships.create!(user: create_user(name: "Bea"), role: "member", phone_number: CELL)
    @conversation = create_conversation(@agent)
    @texts = stub_voipms
  end

  teardown do
    remove_voipms_settings
    remove_email_settings
  end

  test "a member's text and a member's email taken in one turn are each answered on their own channel" do
    asked("text:1", "Where are we?", { "via" => "Text", "to" => CELL }, entry_id: 1)
    asked("email:1", "And the quote?", { "via" => "Email", "to" => MAIL, "subject" => "Quote", "message_id" => "q1@example.com" }, entry_id: 2)
    @conversation.messages.create!(entry_key: "e3", entry_id: 3, role: "assistant", content: "On it: the quote goes Friday.")

    perform_enqueued_jobs { @conversation.answer_back }

    assert_equal [ "On it: the quote goes Friday." ], texts_in(@texts)
    assert_equal [ [ MAIL ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  test "only what came since her last answer is answered, and each once" do
    asked("text:1", "Where are we?", { "via" => "Text", "to" => CELL }, entry_id: 1)
    @conversation.messages.create!(entry_key: "e2", entry_id: 2, role: "assistant", content: "Booked.")
    perform_enqueued_jobs { @conversation.answer_back }
    asked("email:1", "And the quote?", { "via" => "Email", "to" => MAIL, "subject" => "Quote", "message_id" => "q1@example.com" }, entry_id: 3)
    @conversation.messages.create!(entry_key: "e4", entry_id: 4, role: "assistant", content: "Friday.")

    2.times { perform_enqueued_jobs { @conversation.answer_back } }

    assert_equal [ "Booked." ], texts_in(@texts)
    assert_equal [ [ MAIL ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  # Its turn ended in a tool call, with no words after it: the next words answer it.
  test "a message taken while she was working, between her calls, is answered with the rest" do
    asked("text:1", "Where are we?", { "via" => "Text", "to" => CELL }, entry_id: 1)
    @conversation.messages.create!(entry_key: "e2", entry_id: 2, role: "assistant", content: "",
      tool_calls: [ { "id" => "c1", "name" => "read_calendar", "arguments" => {} } ])
    asked("email:1", "And the quote?", { "via" => "Email", "to" => MAIL, "subject" => "Quote", "message_id" => "q1@example.com" }, entry_id: 3)
    @conversation.messages.create!(entry_key: "e4", entry_id: 4, role: "assistant", content: "Friday.")

    perform_enqueued_jobs { @conversation.answer_back }

    assert_equal [ "Friday." ], texts_in(@texts)
    assert_equal [ [ MAIL ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  # Her answer is the lower bound. A message before it, even one never answered back (she
  # answered it some other way), is not answered by later words.
  test "a message from before her last answer is never answered by later words" do
    asked("text:1", "Where are we?", { "via" => "Text", "to" => CELL }, entry_id: 1)
    @conversation.messages.create!(entry_key: "e2", entry_id: 2, role: "assistant", content: "Booked.")
    asked("email:1", "And the quote?", { "via" => "Email", "to" => MAIL, "subject" => "Quote", "message_id" => "q1@example.com" }, entry_id: 3)
    @conversation.messages.create!(entry_key: "e4", entry_id: 4, role: "assistant", content: "Friday.")

    perform_enqueued_jobs { @conversation.answer_back }

    assert_empty texts_in(@texts)
    assert_equal [ [ MAIL ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  # The day's twenty hold for answers back too. At 19 sent, two members' texts in one turn
  # get one text back between them.
  test "at nineteen texts sent today, two members' texts in one turn get one text back" do
    19.times { |n| @conversation.invocations.create!(task_id: "t#{n}", call_id: "s#{n}", tool_name: "send_text", arguments: {}, digest: "d#{n}", state: "succeeded") }
    asked("text:1", "Where are we?", { "via" => "Text", "to" => CELL }, entry_id: 1)
    @agent.workspace.memberships.create!(user: create_user(name: "Cy"), role: "member", phone_number: "6045550188")
    asked("text:2", "And me?", { "via" => "Text", "to" => "6045550188" }, entry_id: 2)
    @conversation.messages.create!(entry_key: "e3", entry_id: 3, role: "assistant", content: "Booked.")

    perform_enqueued_jobs { @conversation.answer_back }

    assert_equal 1, texts_in(@texts).size
  end

  # An email she sent to one member doesn't answer another's.
  test "her email to one member leaves another member's email in the same turn answered back" do
    asked("email:1", "And the quote?", { "via" => "Email", "to" => MAIL, "subject" => "Quote", "message_id" => "q1@example.com" }, entry_id: 1)
    @conversation.invocations.create!(task_id: "t1", call_id: "c1", tool_name: "send_email", digest: "d", state: "succeeded",
      arguments: { "to" => "bob@agents.example", "subject" => "Hi", "body" => "Hello" })
    @conversation.messages.create!(entry_key: "e2", entry_id: 2, role: "assistant", content: "Friday.")

    perform_enqueued_jobs { @conversation.answer_back }

    assert_equal [ [ MAIL ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  test "her email to that member herself is her answer, and none goes back" do
    asked("email:1", "And the quote?", { "via" => "Email", "to" => MAIL, "subject" => "Quote", "message_id" => "q1@example.com" }, entry_id: 1)
    @conversation.invocations.create!(task_id: "t1", call_id: "c1", tool_name: "send_email", digest: "d", state: "succeeded",
      arguments: { "to" => "Alice@Example.com", "subject" => "Quote", "body" => "Friday." })
    @conversation.messages.create!(entry_key: "e2", entry_id: 2, role: "assistant", content: "Sent it.")

    perform_enqueued_jobs { @conversation.answer_back }

    assert_empty ActionMailer::Base.deliveries
  end

  # A Gmail draft she sent names nobody, so it counts as her answer, and none goes back.
  test "her run sends a Gmail draft, which names nobody, and no email goes back" do
    asked("email:1", "And the quote?", { "via" => "Email", "to" => MAIL, "subject" => "Quote", "message_id" => "q1@example.com" }, entry_id: 1)
    @conversation.invocations.create!(task_id: "t1", call_id: "c1", tool_name: "mcp__gmail__send_draft", digest: "d", state: "succeeded",
      arguments: { "draft_id" => "d1" })
    @conversation.messages.create!(entry_key: "e2", entry_id: 2, role: "assistant", content: "Sent the draft.")

    perform_enqueued_jobs { @conversation.answer_back }

    assert_empty ActionMailer::Base.deliveries
  end

  # On the send path, two texts from one member in one turn ("hi", then the question)
  # had the same reply texted twice, two against the day's twenty; two emails in one thread were answered twice.
  test "two texts from one member taken in one turn get one text back, and neither is answered again" do
    asked("text:1", "hi", { "via" => "Text", "to" => CELL }, entry_id: 1)
    asked("text:2", "Where are we?", { "via" => "Text", "to" => CELL }, entry_id: 2)
    @conversation.messages.create!(entry_key: "e3", entry_id: 3, role: "assistant", content: "Booked.")

    2.times { perform_enqueued_jobs { @conversation.answer_back } }

    assert_equal [ "Booked." ], texts_in(@texts)
    assert @conversation.submissions.all?(&:answered_back_at), "both claimed, so the next turn answers neither"
  end

  # The answer threads under what she wrote last.
  test "two emails in one thread taken in one turn get one email back, in reply to the later" do
    asked("email:1", "Quote?", { "via" => "Email", "to" => MAIL, "subject" => "Quote", "message_id" => "q1@example.com" }, entry_id: 1)
    asked("email:2", "Also Friday?", { "via" => "Email", "to" => MAIL, "subject" => "Re: Quote", "message_id" => "q2@example.com" }, entry_id: 2)
    @conversation.messages.create!(entry_key: "e3", entry_id: 3, role: "assistant", content: "Friday, yes.")

    2.times { perform_enqueued_jobs { @conversation.answer_back } }

    mail = ActionMailer::Base.deliveries.sole
    assert_equal "<q2@example.com>", mail["In-Reply-To"].to_s.then { it.start_with?("<") ? it : "<#{it}>" }
    assert_equal "Re: Quote", mail.subject
    assert @conversation.submissions.all?(&:answered_back_at)
  end

  test "a failed turn sends unfinished once per sender and channel across batched messages and claims all" do
    asked("text:1", "hi", { "via" => "Text", "to" => CELL }, entry_id: 1)
    asked("text:2", "Where are we?", { "via" => "Text", "to" => CELL }, entry_id: 2)
    asked("email:1", "Quote?", { "via" => "Email", "to" => MAIL, "subject" => "Quote", "message_id" => "q1@example.com" }, entry_id: 3)

    2.times { perform_enqueued_jobs { @conversation.answer_back(failed: true) } }

    assert_equal [ Conversation::AnswerBack.unfinished_line ], texts_in(@texts)
    assert_equal [ [ MAIL ] ], ActionMailer::Base.deliveries.map(&:to)
    assert @conversation.submissions.all?(&:answered_back_at)
  end

  private
    def asked(request_id, words, answer_back, entry_id:)
      @conversation.submissions.create!(request_id:, input_digest: "d", payload_digest: "d", definition_digest: "d", answer_back:)
      @conversation.messages.create!(entry_key: "e#{entry_id}", entry_id:, role: "user", content: words, request_id:)
    end
end
