require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# A text her agent held while paused (Conversation::Holding) is answered back,
# once, when the turn it started ends in words: as a text taken in at once is.
# Held, it may reach the agent under its own id, or as a copy pulled back from
# the sidecar (Submission#held_copy), once or again across a second pause.
class Conversation::HeldAnswerBackTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  CELL = "6045550199"
  WORDS = "Thursday at noon works."

  setup do
    install_sidecar_settings
    install_voipms_settings
    @texts = stub_voipms
    @agent = create_user(name: "Robin").agents.sole
    @agent.update_columns(phone_number: "6475550123")
    @conversation = create_conversation(@agent)
    @entry = 0
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "a text held while paused, sent on resume under its own id, is answered back once" do
    @agent.update!(paused_at: Time.current)
    @conversation.receive("Lunch Thursday?", from: CELL, via: "Text", request_id: "text:#{@agent.id}:1",
      answer_back: { "via" => "Text", "to" => CELL })
    received = @conversation.submissions.find_by!(request_id: "text:#{@agent.id}:1")
    assert received.held?, "held while paused"

    turn_ends_in_words(received.request_id)

    assert_equal [ WORDS ], texts_to_cell
  end

  test "a text pulled back from the sidecar as a held copy is answered back once" do
    original = sent_text(2)
    @agent.update!(paused_at: Time.current)

    turn_ends_in_words(original.held_copy.request_id)

    assert_equal [ WORDS ], texts_to_cell
  end

  test "a text pulled back by two pauses, a copy of its copy, is answered back once" do
    original = sent_text(3)
    @agent.update!(paused_at: Time.current)
    copy = original.held_copy
    copy.update!(accepted_at: Time.current)
    @agent.update!(paused_at: 1.second.from_now)

    turn_ends_in_words(copy.held_copy.request_id)

    assert_equal [ WORDS ], texts_to_cell
  end

  private
    # A text the sidecar took, waiting in its queue.
    def sent_text(id)
      @conversation.submissions.create!(request_id: "text:#{@agent.id}:#{id}", input_digest: "d", payload_digest: "d", definition_digest: "d",
        payload: { "requestId" => "text:#{@agent.id}:#{id}", "content" => "Lunch Thursday?" }.to_json, accepted_at: Time.current,
        answer_back: { "via" => "Text", "to" => CELL })
    end

    # The thread as the sidecar reports it: her text under the id it went in by, and the agent's words after.
    def turn_ends_in_words(request_id)
      @conversation.messages.create!(role: "user", content: "Lunch Thursday?", entry_id: @entry += 1, entry_key: @entry.to_s, request_id: request_id)
      @conversation.messages.create!(role: "assistant", content: WORDS, entry_id: @entry += 1, entry_key: @entry.to_s)
      perform_enqueued_jobs(only: AnswerBackJob) { @conversation.answer_back }
    end

    def texts_to_cell = texts_in(@texts.select { it["dst"] == CELL })
end
