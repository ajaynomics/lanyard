require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"
require_relative "../../test_helpers/email_test_helper"

# With headless delivery (Delivery), a turn with no one to answer, her own
# alarm or a routine, sends her final words to her owner: by text to her
# confirmed phone, else by email (Conversation::AnswerBack.headless). Never past
# AnswerBack.to's refusals: a phone that texted STOP gets email instead. A
# message her owner typed in the app is answered in the app, as always; unset,
# nothing changes.
class Conversation::HeadlessDeliveryTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, EmailTestHelper, ActiveJob::TestHelper, ActionMailer::TestHelper

  CELL = "6045550199"
  WORDS = "Your 9:00 is moved to Friday."

  setup do
    ActionMailer::Base.deliveries.clear
    install_email_settings
    install_sidecar_settings
    install_voipms_settings
    @texts = stub_voipms
    @owner = create_user(name: "Robin", email: "robin@example.com")
    @agent = @owner.agents.sole
    @agent.update_columns(phone_number: "6475550123")
    @conversation = create_conversation(@agent)
    ApprovalPhone.create!(user: @owner, agent: @agent, number: CELL, confirmed_at: Time.current, texts_agreed_at: Time.current)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/submissions\z}).to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
    @entry = 0
  end

  teardown do
    remove_email_settings
    remove_voipms_settings
    remove_sidecar_settings
  end

  # A headless text from her alarm or a routine opens "Reminder: ",
  # so it reads as one; the app's own words (say, unfinished) and her mail don't.
  test "headless, an alarm's turn texts her words to the owner's confirmed phone, as a reminder" do
    @agent.update!(delivery: "headless")
    alarm_rang
    said WORDS
    answered_back

    assert_equal [ CELL ], @texts.select { it["method"] == "sendSMS" }.map { it["dst"] }
    assert_equal [ "Reminder: #{WORDS}" ], texts_in(@texts)
  end

  test "headless, words that already open with Reminder: are not given a second" do
    @agent.update!(delivery: "headless")
    alarm_rang
    said "reminder: #{WORDS}"
    answered_back

    assert_equal [ "reminder: #{WORDS}" ], texts_in(@texts)
  end

  test "headless, a reminder whose words run long is still cut to one text" do
    @agent.update!(delivery: "headless")
    alarm_rang
    said "x" * 3000
    answered_back

    limit = @agent.carrier::TEXT_LIMIT
    assert_equal [ "Reminder: #{"x" * 3000}".truncate(limit) ], texts_in(@texts)
  end

  test "headless, an alarm's words in markdown read as a reminder in plain text" do
    @agent.update!(delivery: "headless")
    alarm_rang
    said "## Dentist\n\n- Friday at 9"
    answered_back

    assert_equal [ "Reminder: Dentist\n- Friday at 9" ], texts_in(@texts)
  end

  test "headless, a routine's turn texts her words to the owner's confirmed phone" do
    @agent.update!(delivery: "headless")
    @conversation.receive("Send the weekly summary", from: "your schedule", via: "Routine", trusted: true, request_id: "routine:1")
    in_thread("routine:1")
    said WORDS
    answered_back

    assert_equal [ "Reminder: #{WORDS}" ], texts_in(@texts)
  end

  test "headless, an owner whose cell agreed to no texts gets her words by email" do
    @owner.approval_phone.update!(texts_agreed_at: nil)
    @agent.update!(delivery: "headless")
    alarm_rang
    said WORDS
    answered_back

    assert_empty texts_in(@texts)
    assert_equal [ [ @owner.email ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  test "headless, an owner's phone that texted STOP gets her words by email instead" do
    @agent.update!(delivery: "headless")
    @agent.stop_texts(CELL)
    alarm_rang
    said WORDS
    answered_back

    assert_empty texts_in(@texts)
    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ "robin@example.com" ], mail.to
    assert_match WORDS, mail.text_part&.decoded || mail.body.decoded
    assert_no_match(/Reminder:/, mail.text_part&.decoded || mail.body.decoded, "mail is not a text: no prefix")
  end

  test "unset, an alarm's turn sends nothing, as today" do
    alarm_rang
    said WORDS
    answered_back

    assert_empty texts_in(@texts)
    assert_empty ActionMailer::Base.deliveries
  end

  test "headless, a message the owner typed in the app is answered in the app" do
    @agent.update!(delivery: "headless")
    typed_in_app
    said WORDS
    answered_back

    assert_empty texts_in(@texts)
    assert_empty ActionMailer::Base.deliveries
  end

  test "headless, an alarm's turn stopped at the cap on awake computers texts the owner that, in her words" do
    @agent.update!(delivery: "headless")
    alarm_rang
    said ""
    @conversation.update_columns(status: "running", execution_status: "running", failure: Conversation::Failure::COMPUTERS_BUSY)
    perform_enqueued_jobs(only: [ AnswerBackJob, MailDeliveryJob, AnswerDeliveryJob ]) { @conversation.settle(execution: "error") }

    assert_equal [ Conversation::Failure.computers_full[:text] ], texts_in(@texts)
  end

  # Headless mail answers no message of hers, so its subject is the words'
  # own first sentence, cut at a word to 60 characters, never "Re:".
  test "headless mail is titled with its first sentence, cut at a word to 60 characters" do
    emailed_headless "Your dentist appointment on Tuesday morning has been moved to Friday at nine. Nothing else changed."

    assert_equal "Your dentist appointment on Tuesday morning has been moved", ActionMailer::Base.deliveries.sole.subject
  end

  test "headless mail whose first sentence says nothing is a note from her" do
    emailed_headless "...\n\nYour 9:00 is moved to Friday."

    assert_equal "A note from #{@agent.name}", ActionMailer::Base.deliveries.sole.subject
  end

  test "headless mail whose first sentence is two words is a note from her too" do
    emailed_headless "All done. Your 9:00 is moved to Friday."

    assert_equal "A note from #{@agent.name}", ActionMailer::Base.deliveries.sole.subject
  end

  test "headless mail whose first sentence is three words is titled with it" do
    emailed_headless "Moved to Friday. Nothing else changed."

    assert_equal "Moved to Friday.", ActionMailer::Base.deliveries.sole.subject
  end

  test "headless, mail answering her own email keeps its Re: subject" do
    @agent.update!(delivery: "headless")
    @conversation.submissions.create!(request_id: "email:#{@agent.id}:m1", input_digest: "d", payload_digest: "d", definition_digest: "d",
      answer_back: { "via" => "Email", "to" => "robin@example.com", "subject" => "Dentist" })
    in_thread("email:#{@agent.id}:m1")
    said WORDS
    answered_back

    assert_equal "Re: Dentist", ActionMailer::Base.deliveries.sole.subject
  end

  # Headless reaches the owner only where no one else could be answered: an
  # alarm or a routine. A turn from Concourse, Campfire, Telegram or an
  # approval has its own way back, or none, and never texts her.
  { "Concourse mail" => "a peer on Concourse", "Campfire" => "Sam in the Shop room", "Telegram" => "Sam on Telegram",
    "Approval" => "the person you asked" }.each_with_index do |(via, from), index|
    test "headless, a turn on #{via} sends the owner nothing" do
      @agent.update!(delivery: "headless")
      @conversation.receive("Is the 9:00 still on?", from: from, via: via, request_id: "#{via.parameterize}:#{index}")
      in_thread("#{via.parameterize}:#{index}")
      said WORDS
      answered_back

      assert_empty texts_in(@texts)
      assert_empty ActionMailer::Base.deliveries
    end
  end

  test "headless, a text from someone outside, with no answer back of its own, sends the owner nothing" do
    @agent.update!(delivery: "headless")
    @conversation.receive("Is the 9:00 still on?", from: "2125550100", via: "Text", request_id: "text:#{@agent.id}:1")
    in_thread("text:#{@agent.id}:1")
    said WORDS
    answered_back

    assert_empty texts_in(@texts)
    assert_empty ActionMailer::Base.deliveries
  end

  private
    def alarm_rang
      @conversation.receive("Dentist at 9:00", from: "your own calendar and task lists", via: "Task alarm",
        request_id: "alarm:#{@agent.id}:1", quiet_ok: true)
      in_thread("alarm:#{@agent.id}:1")
    end

    # An alarm's turn, headless, ending in `words`, with her phone stopped so they go by email.
    def emailed_headless(words)
      @agent.update!(delivery: "headless")
      @agent.stop_texts(CELL)
      alarm_rang
      said words
      answered_back
    end

    def typed_in_app
      @conversation.submit("Move my 9:00 to Friday", request_id: "app:1")
      in_thread("app:1")
    end

    # The sidecar's copy of the message, as the thread's sync keeps it.
    def in_thread(request_id)
      @entry += 1
      @conversation.messages.create!(role: "user", content: "message", entry_id: @entry, entry_key: @entry.to_s, request_id: request_id)
    end

    def said(words)
      @entry += 1
      @conversation.messages.create!(role: "assistant", content: words, entry_id: @entry, entry_key: @entry.to_s)
    end

    def answered_back
      perform_enqueued_jobs(only: [ AnswerBackJob, MailDeliveryJob, AnswerDeliveryJob ]) { @conversation.answer_back }
    end
end
