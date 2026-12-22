require "test_helper"
require_relative "../test_helpers/text_journey_helper"

# 10DLC: an owner who left the texting box
# unticked is texted nothing her agent starts. Her texts still reach it, and
# its answers to them come back by text, as do STOP, START and HELP's.
class UntickedTextsJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper

  setup { start_journey(texts_agreed: false) }
  teardown { end_journey }

  test "unticked, she gets no text but answers to hers, and STOP, START and HELP's" do
    asked = owner_texts("What's on Thursday?")
    assert_includes thread_words.last, "What's on Thursday?"
    run_ends(asked, "Dentist at noon.")
    assert_equal [ "Dentist at noon." ], texts_to_owner, "her text is answered by text"

    owner_texts("HELP")
    assert_includes texts_to_owner.last, "texts from your assistant at"
    assert_equal 2, texts_to_owner.size

    # A turn that answers no text of hers: what the agent starts to her cell is refused, and nothing goes.
    @conversation.receive("Brief me.", from: "your schedule", via: "Routine", request_id: "routine:1", when_busy: "followUp", quiet_ok: true)
    settle_jobs
    started = agent_calls("send_text", { "to" => CELL, "body" => "Your brief: nothing today." })
    assert_equal "failed", started.reload.state
    assert_equal 2, texts_to_owner.size, "nothing she didn't ask for"

    owner_texts("STOP")
    assert_includes texts_to_owner.last, "you won't get more texts from this number"
    owner_texts("START")
    assert_includes texts_to_owner, Agent::IncomingText.fill(Agent::IncomingText::STARTED.first)
  end
end
