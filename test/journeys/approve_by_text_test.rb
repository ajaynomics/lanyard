require "test_helper"
require_relative "../test_helpers/text_journey_helper"
require_relative "../test_helpers/email_test_helper"

# Journey 2, approve by text: what her agent must ask first goes to her cell as
# a card with a code (ApprovalText); her YES with that code lets it act, once,
# her NO sends nothing, and neither answer reaches her agent's thread.
class ApproveByTextJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper, EmailTestHelper

  ASK = /\A[^:]+: Allow (.+) to (.+)\? Reply YES (\d{4}) or NO\.\z/
  CONTACT_NUMBER = "4165550188"
  RECIPIENT = "clinic@example.test"
  OTHER_RECIPIENT = "billing@example.test"

  setup do
    start_journey
    install_email_settings
    Rails.application.config.x.mail.merge!(
      domain: "agents.example.test",
      smtp_address: "smtp.agents.example.test",
      imap_address: "imap.agents.example.test"
    )
    ActionMailer::Base.deliveries.clear
    @agent.update!(asks_every_text: true)
    @owner.update!(when_missed: "text")
  end
  teardown do
    remove_email_settings
    end_journey
  end

  test "an email ask goes to her cell; YES with its code sends it once, and NO sends nothing" do
    owner_texts("Email the clinic that I'm running ten minutes late.")
    email = { "to" => [ RECIPIENT ], "subject" => "Running late", "body" => "Running ten minutes late." }
    card = agent_calls("send_email", email, call_id: "c-mail-yes")

    assert_equal "waiting", @last_invocation_response["status"]
    assert card.awaiting_person?, "an email to someone outside asks her first"
    assert_empty emails_to(RECIPIENT), "nothing is sent before she answers"
    ask = texts_to_owner.last
    code = ask[ASK, 3]
    assert code, "the approval ask went to her cell: #{ask.inspect}"
    in_thread = thread_words.size

    wrong = format("%04d", (code.to_i + 1) % 10_000)
    owner_texts("YES #{wrong}")
    assert card.reload.awaiting_person?, "a wrong code never approves the email"
    assert_empty emails_to(RECIPIENT)
    assert_includes texts_to_owner.last, "doesn't match"
    assert_equal in_thread, thread_words.size, "a wrong-code YES never reaches her agent"

    owner_texts("YES #{code}")

    assert_equal 1, Approval.where(invocation: card).count
    assert card.reload.approved?
    assert ApprovalText.find_by!(invocation: card).answered_at, "the card's text is answered"
    assert_includes texts_to_owner.last, "going ahead"
    assert_equal in_thread, thread_words.size, "her YES is not a message to her agent"
    assert_not thread_words.any? { it.include?("YES #{code}") }

    # Sidecar wakes and resumes the approved call; InvocationJob delivers once, then a replay returns done without resending.
    agent_calls("send_email", email, call_id: card.call_id)
    assert card.reload.succeeded?
    assert_equal 1, emails_to(RECIPIENT).size, "sent once after YES"
    sent = emails_to(RECIPIENT).sole
    assert_equal "Running late", sent.subject
    assert_includes sent.text_part.decoded, "Running ten minutes late."

    agent_calls("send_email", email, call_id: card.call_id)
    assert_equal "done", @last_invocation_response["status"]
    assert_equal false, @last_invocation_response["isError"]
    assert_equal 1, emails_to(RECIPIENT).size, "replaying the call never sends a second email"

    # A second email ask declined with NO sends nothing, and the NO never reaches the thread.
    second = { "to" => [ OTHER_RECIPIENT ], "subject" => "Cancel account", "body" => "Please cancel today." }
    declined = agent_calls("send_email", second, call_id: "c-mail-no")

    assert_equal "waiting", @last_invocation_response["status"]
    assert declined.awaiting_person?
    assert_empty emails_to(OTHER_RECIPIENT)
    assert texts_to_owner.last[ASK, 3], "the second ask went to her cell"
    in_thread = thread_words.size

    owner_texts("NO")

    assert declined.reload.denied?
    assert ApprovalText.find_by!(invocation: declined).answered_at
    assert_includes texts_to_owner.last, "won't go ahead"
    assert_equal in_thread, thread_words.size, "her NO is not a message to her agent"
    assert_not thread_words.any? { it.include?("NO") }

    agent_calls("send_email", second, call_id: declined.call_id)
    assert_equal "done", @last_invocation_response["status"]
    assert_equal true, @last_invocation_response["isError"]
    assert_match(/declined/i, @last_invocation_response.dig("result", "error").to_s)
    assert_empty emails_to(OTHER_RECIPIENT), "a NO sends nothing"
  end

  test "a card texted to her cell, her YES with its code lets the agent act once, and the YES never reaches the thread" do
    texted_before(@agent, CONTACT_NUMBER)
    owner_texts("Tell the contact I'm running late.")
    card = agent_calls("send_text", { "to" => CONTACT_NUMBER, "body" => "Running ten minutes late." })
    assert card.awaiting_person?, "a text to an outside number asks her first"
    ask = texts_to_owner.last
    code = ask[ASK, 3]
    assert code, "the card went to her cell: #{ask.inspect}"
    in_thread = thread_words.size

    owner_texts("YES #{code}")

    assert_equal 1, Approval.where(invocation: card).count
    assert card.reload.approved?
    assert ApprovalText.sole.answered_at, "the card's text is answered"
    assert_equal in_thread, thread_words.size, "her YES is not a message to her agent"
    assert_not thread_words.any? { it.include?("YES #{code}") }

    agent_calls("send_text", { "to" => CONTACT_NUMBER, "body" => "Running ten minutes late." }, call_id: card.call_id)
    assert_equal [ "Running ten minutes late." ], texts_to(CONTACT_NUMBER), "it acted once"
  end

  private
    def emails_to(address) = ActionMailer::Base.deliveries.select { it.to == [ address ] }
end
