require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# A message from her owner by text or email is answered on that channel
# (Conversation#answer_back): with her final words; or, when a tool call came
# last, her last words of the turn. A run that failed, or ended on an error,
# sends one plain line saying so. A turn that ended well with no words ("ok",
# or a calendar write said nothing of) sends nothing. Once, and never when a
# send tool already answered.
class Conversation::OwedReplyTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  CELL = "6045550199"
  OTHER = "6045550177"
  WORDS = "Tuesday works."

  setup do
    install_sidecar_settings
    install_voipms_settings
    @texts = stub_voipms
    @owner = create_user(name: "Robin", email: "robin@example.com")
    @agent = @owner.agents.sole
    @agent.update_columns(phone_number: "6475550123")
    @conversation = create_conversation(@agent)
    @entry = 0
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "a turn that ends in words sends them" do
    texted_in
    said WORDS
    answered_back
    assert_equal [ WORDS ], texts_in(@texts)
  end

  test "a turn that ends on a tool call sends her last words of the turn" do
    texted_in
    said "Checking your calendar.", tool_calls: [ { "id" => "c1", "name" => "calendar" } ]
    said WORDS
    said "", tool_calls: [ { "id" => "c2", "name" => "remember_note" } ]
    answered_back
    assert_equal [ WORDS ], texts_in(@texts)
  end

  test "a turn that ends well on a tool call with no words of its own sends nothing, not the error line" do
    said "From an earlier turn."
    texted_in
    said "", tool_calls: [ { "id" => "c1", "name" => "calendar" } ]
    answered_back
    assert_empty texts_in(@texts)
  end

  test "a turn that fails after a tool call with no words sends the error line, once" do
    texted_in
    said "", tool_calls: [ { "id" => "c1", "name" => "calendar" } ]
    answered_back(failed: true)
    answered_back(failed: true)
    assert_equal [ unfinished ], texts_in(@texts)
  end

  test "a turn that ends in an error sends the plain line, never the error" do
    texted_in
    said "Checking.", tool_calls: [ { "id" => "c1", "name" => "calendar" } ]
    said "Provider overloaded (529)", error: true
    answered_back(failed: true)
    assert_equal [ unfinished ], texts_in(@texts)
  end

  test "an error message last, even without the run failing, is never sent as her answer" do
    texted_in
    said "Provider overloaded (529)", error: true
    answered_back
    assert_equal [ unfinished ], texts_in(@texts)
  end

  test "an error said earlier in a turn that then ended well is never sent as her words" do
    texted_in
    said "Provider overloaded (529)", error: true
    said "", tool_calls: [ { "id" => "c1", "name" => "calendar" } ]
    answered_back
    assert_empty texts_in(@texts)
  end

  test "once, however often the end is replayed" do
    texted_in
    said "", tool_calls: [ { "id" => "c1", "name" => "calendar" } ]
    2.times { answered_back }
    answered_back(failed: true)
    assert_equal [ unfinished ], texts_in(@texts)
  end

  test "nothing when a send tool already answered, whatever the turn ends on" do
    submission = texted_in
    @conversation.invocations.create!(task_id: "t1", digest: "d", call_id: "c1", tool_name: "send_text", arguments: { "to" => CELL, "body" => WORDS },
      created_at: submission.created_at + 1.second)
    said "", tool_calls: [ { "id" => "c1", "name" => "send_text" } ]
    answered_back(failed: true)
    assert_empty texts_in(@texts)
  end

  test "a run that fails sends the line as it settles" do
    texted_in
    said "Checking.", tool_calls: [ { "id" => "c1", "name" => "calendar" } ]
    @conversation.update_columns(status: "running", execution_status: "running")
    perform_enqueued_jobs(only: AnswerBackJob) { @conversation.settle(execution: "error") }
    assert_equal [ unfinished ], texts_in(@texts)
  end

  test "an error last, after words earlier in the turn, sends the plain line, not those words" do
    texted_in
    said WORDS
    said "Provider overloaded (529)", error: true
    answered_back
    assert_equal [ unfinished ], texts_in(@texts)
  end

  test "a blank message after her words doesn't hide them" do
    texted_in
    said WORDS
    said ""
    said "", tool_calls: [ { "id" => "c1", "name" => "calendar" } ]
    answered_back
    assert_equal [ WORDS ], texts_in(@texts)
  end

  test "a turn that ends well with words that say nothing sends nothing" do
    texted_in
    said ""
    answered_back
    assert_empty texts_in(@texts)
  end

  test "at the cap on awake computers she says that alone, not the plain line too" do
    texted_in
    said "", tool_calls: [ { "id" => "c1", "name" => "calendar" } ]
    @conversation.update_columns(status: "running", execution_status: "running", failure: Conversation::Failure::COMPUTERS_BUSY)
    perform_enqueued_jobs(only: AnswerBackJob) { @conversation.settle(execution: "error") }
    assert_equal [ Conversation::Failure.computers_full[:text] ], texts_in(@texts)
  end

  test "a send stopped at the monthly ceiling sends nothing to whoever wrote before" do
    unanswered_turn
    texted_to_her(OTHER)
    perform_enqueued_jobs(only: AnswerBackJob) { @conversation.stop_for_monthly_ceiling }
    assert_empty texts_in(@texts)
  end

  test "a send whose held computer never came sends nothing to whoever wrote before" do
    unanswered_turn
    @agent.create_computer!(provider: "sprites", state: "on", held_at: Time.current)
    stopped = texted_to_her(OTHER)
    stopped.update_columns(waiting_for_computer: true)
    perform_enqueued_jobs(only: AnswerBackJob) { stopped.computer_hold_expired }
    assert_equal Conversation::Failure::COMPUTER_HOLD_EXPIRED, @conversation.reload.failure
    assert_empty texts_in(@texts)
  end

  # A stalled run did reach her thread, so its sender is owed the line (Conversation#recover keeps owed).
  test "a run stalled past the limit sends the line once to the text it was on" do
    texted_in
    said "", tool_calls: [ { "id" => "c1", "name" => "calendar" } ]
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/cancellations\z}).to_return(status: 202, body: "{}")
    @conversation.update_columns(status: "running", execution_status: "running", stalled_at: (Conversation::STALL_LIMIT + 1.minute).ago)
    perform_enqueued_jobs(only: AnswerBackJob) { 2.times { @conversation.reload.recover } }
    assert_equal [ unfinished ], texts_in(@texts)
  end

  test "the line names the install's support address" do
    with_setting(:app, :support_address, "help@example.test") do
      assert_equal "I hit a problem and couldn't finish that. Please send it again, and if it still fails, write to help@example.test.",
        Conversation::AnswerBack.unfinished_line
    end
  end

  # Unset, config/app.yml gives APP__SUPPORT_ADDRESS's placeholder, which is no one's to write to.
  test "with no support address set, the line stops at sending it again" do
    [ "support@example.com", nil, "" ].each do |unset|
      with_setting(:app, :support_address, unset) do
        assert_equal "I hit a problem and couldn't finish that. Please send it again.", Conversation::AnswerBack.unfinished_line
      end
    end
    assert_equal "\"support@example.com\"", Rails.root.join("config/app.yml").read[/support_address: .*\|\| ("[^"]+")/, 1], "the placeholder app.yml gives"
  end

  private
    def unfinished = Conversation::AnswerBack.unfinished_line

    def texted_in(id = 1)
      submission = @conversation.submissions.create!(request_id: "text:#{@agent.id}:#{id}", input_digest: "d",
        payload_digest: "d", definition_digest: "d", answer_back: { "via" => "Text", "to" => CELL })
      @entry += 1
      @conversation.messages.create!(role: "user", content: "Can we meet?", entry_id: @entry, entry_key: @entry.to_s, request_id: submission.request_id)
      submission
    end

    # A text she has, its turn said but never sent back (as before an owed reply always went).
    def unanswered_turn
      texted_in
      said WORDS
    end

    # A text to her not yet in her thread.
    def texted_to_her(from, id = 2)
      @conversation.submissions.create!(request_id: "text:#{@agent.id}:#{id}", input_digest: "d",
        payload_digest: "d", definition_digest: "d", answer_back: { "via" => "Text", "to" => from })
    end

    def said(words, tool_calls: [], error: false)
      @entry += 1
      @conversation.messages.create!(role: "assistant", content: words, entry_id: @entry, entry_key: @entry.to_s, tool_calls:, error:)
    end

    def answered_back(failed: false)
      perform_enqueued_jobs(only: AnswerBackJob) { @conversation.answer_back(failed:) }
    end
end
