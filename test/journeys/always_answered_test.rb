require "test_helper"
require_relative "../test_helpers/text_journey_helper"

# Journey 1, always answered: whatever happens to her run, the owner who
# texted hears back by text, never silence. A run that ends in words texts them
# back (Conversation#answer_back); one that fails texts the approved line that
# it couldn't finish, with where to write.
class AlwaysAnsweredJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper

  setup { start_journey }
  teardown { end_journey }

  test "a text is answered by text, and a run that fails is answered with what went wrong, never silence" do
    asked = owner_texts("What's on Thursday?")
    assert_includes thread_words.last, "What's on Thursday?", "her text reached her agent"

    run_ends(asked, "Dentist at noon.")
    assert_equal [ "Dentist at noon." ], texts_to_owner

    # Replaying the end of the run never sends a duplicate reply text.
    run_ends(asked, "Dentist at noon.")
    assert_equal [ "Dentist at noon." ], texts_to_owner, "answered once"

    # Without a custom support address: plain couldn't-finish line, never silence.
    asked = owner_texts("And Friday?")
    run_ends(asked, failure: "model_request_failed")
    assert_equal 2, texts_to_owner.size, "the failed run is answered by text too"
    assert_equal "I hit a problem and couldn't finish that. Please send it again.", texts_to_owner.last

    # An install with a support address of its own: the line says where to write.
    with_setting(:app, :support_address, "help@example.test") do
      asked = owner_texts("And Saturday?")
      run_ends(asked, failure: "model_request_failed")
    end

    assert_equal 3, texts_to_owner.size, "the failed run with support address is answered by text too"
    assert_equal "I hit a problem and couldn't finish that. Please send it again, and if it still fails, write to help@example.test.", texts_to_owner.last
  end
end
