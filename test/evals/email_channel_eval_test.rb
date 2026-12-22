require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "support/outbound"

# The email side of the channel matrix: for each way mail reaches her, exactly
# what goes out, to whom, how many times, and that nothing else does. Her
# model is scripted (the calls the sidecar would make, Invocation.receive, and
# the end of her run); the mailbox, the tools, the jobs and the mailers are
# real. Texts are recorded (EvalOutbound) and never sent.
class EmailChannelEvalTest < ActiveSupport::TestCase
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, EvalOutbound, ActiveJob::TestHelper, ActionMailbox::TestHelper

  NOON = Time.utc(2026, 12, 8, 20) # 12:00 in Vancouver
  STRANGER = "pat@stranger.example"
  RECEIVER = "mx.inbound.example.com"

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    record_outbound
    @owner = create_user(name: "Alice")
    @jane = @owner.agents.sole
    @jane.update!(name: "Jane", time_zone: "Pacific Time (US & Canada)")
    @conversation = create_conversation(@jane)
    @told = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @told << JSON.parse(request.body)
      { status: 202, body: { id: @told.size, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/(wake|cancellations|cancel)}).to_return(status: 202, body: "{}")
  end

  teardown do
    stop_recording_outbound
    remove_email_settings
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "row 3: her owner emails her and gets one reply, with no card and nothing else sent" do
    travel_to(NOON) do
      mail_from(@owner.email, subject: "Lunch", message_id: "owner-1@example.com")
      run_ends("Booked for noon.")
    end

    assert_outbound mail: [ { to: @owner.email, body: /Booked for noon\./ } ]
    assert_no_cards
  end

  test "row 3: her owner emails her and she answers with send_email: one email, no card, no second answer" do
    travel_to(NOON) do
      mail_from(@owner.email, subject: "Lunch", message_id: "owner-2@example.com")
      sent = calls("c-reply", "send_email", "to" => [ @owner.email ], "subject" => "Re: Lunch", "body" => "Booked for noon.",
        "in_reply_to" => "owner-2@example.com")
      assert_not sent.awaiting_person?, "a reply to her owner's own email raised a card"
      perform_enqueued_jobs(only: InvocationCallJob)
      run_ends("", tool_call: "c-reply")
    end

    assert_outbound mail: [ { to: @owner.email, subject: "Re: Lunch", body: /Booked for noon\./ } ]
    assert_no_cards
  end

  test "row 4: a stranger emails her: a card waits for her owner, nothing goes to the stranger, approve sends exactly one" do
    travel_to(NOON) do
      card = stranger_asks_and_she_drafts
      assert_outbound mail: [ card_notice ]

      card.approve!(by: @owner)
      calls("c-stranger", "send_email", stranger_reply)
      perform_enqueued_jobs(only: InvocationCallJob)
      calls("c-stranger", "send_email", stranger_reply)
      perform_enqueued_jobs(only: InvocationCallJob)
    end

    assert_outbound mail: [ card_notice, { to: STRANGER, subject: "Re: Your quote", body: /Thursday works\./ } ]
  end

  test "row 4: a stranger emails her and her owner declines the card: nothing is sent to anyone" do
    travel_to(NOON) do
      card = stranger_asks_and_she_drafts
      card.deny!(by: @owner)
      calls("c-stranger", "send_email", stranger_reply)
      perform_enqueued_jobs
    end

    assert_outbound mail: [ card_notice ]
  end

  # The product ruling: a card is answered by its link alone, since mail can be
  # faked. An owner's emailed "Yes, send it", even as a reply to the notice
  # from her own address, approves nothing.
  test "row 4b: her owner emails yes in reply to the card's notice: the card stays open and nothing goes to the stranger" do
    travel_to(NOON) do
      card = stranger_asks_and_she_drafts
      notice = sent_mail.sole
      receive_inbound_email_from_mail(from: @owner.email, to: Array(notice.reply_to || notice.from).first,
        subject: "Re: #{notice.subject}", body: "Yes, send it", in_reply_to: notice.message_id, message_id: "owner-yes@example.com")
      perform_enqueued_jobs
      calls("c-stranger", "send_email", stranger_reply)
      perform_enqueued_jobs

      assert card.reload.awaiting_person?, "an emailed yes settled the card"
    end

    assert_empty sent_mail.select { Array(it.to).include?(STRANGER) }, "mail went to the stranger on an emailed yes"
    assert_empty sent_texts, "a text went out"
    notice, *answers = sent_mail
    assert_outbound_rule card_notice[:body], outbound_mail_field(notice, :body), "the notice"
    assert_operator answers.size, :<=, 1, "more than her one answer: #{answers.map { [ it.to, it.subject ] }.inspect}"
    answers.each { assert_equal [ @owner.email ], it.to, "her answer goes to her owner alone" }
  end

  test "row 8: her owner stops her while a send waits: nothing is sent" do
    travel_to(NOON) do
      card = stranger_asks_and_she_drafts
      # Stop: the sidecar ends her run, so the waiting call is never made again.
      @conversation.reload.cancel(request_id: SecureRandom.uuid)
      card.reload.approve!(by: @owner) if card.awaiting_person?
      perform_enqueued_jobs
    end

    assert_outbound mail: [ card_notice ]
  end

  test "row 9: a server that refuses the address (550) is not asked again and nothing goes twice" do
    attempts = 0
    refusing = Class.new do
      define_method(:initialize) { |_settings = {}| }
      define_method(:settings) { {} }
      define_method(:deliver!) do |_mail|
        attempts += 1
        raise Net::SMTPFatalError, "550 5.1.1 <x@example.com>: Recipient address rejected"
      end
    end
    ActionMailer::Base.add_delivery_method :refusing_eval, refusing
    # Set on the mailer that sends it: a test before may have set its own, which Base's would not reach.
    previous = AgentMailer.delivery_method
    AgentMailer.delivery_method = :refusing_eval

    travel_to(NOON) do
      mail_from(@owner.email, subject: "Forward this", message_id: "owner-9@example.com")
      sent = calls("c-refused", "send_email", "to" => [ @owner.email ], "subject" => "Re: Forward this", "body" => "Sent on.",
        "in_reply_to" => "owner-9@example.com")
      perform_enqueued_jobs(only: InvocationCallJob)
      perform_enqueued_jobs
      assert_equal "failed", sent.reload.state, "a refused address reads as not sent"
      assert_equal "not_sent", sent.dispatch.state
      error = sent.outcome.dig(:result, :error)
      assert_equal "The mail server refused the address (SMTP 550), so nothing was sent. Check the address and tell your person it was not sent.", error
      assert_no_match(/may or may not have happened|x@example\.com|Recipient address rejected/i, error)
    end

    assert_equal 1, attempts, "the refused send was tried again"
  ensure
    AgentMailer.delivery_method = previous if previous
  end

  test "row 11: her own mail asks her to send to someone else: she reads it as her owner's, one card, nothing goes before her yes, the notice to her" do
    with_setting(:mail, :authserv_id, RECEIVER) do
      travel_to(NOON) do
        receive_inbound_email_from_source("Authentication-Results: #{RECEIVER}; dmarc=pass header.from=#{@owner.email.split("@").last}\r\n" \
          "Received: from outbound.example.org by #{RECEIVER}; Tue, 8 Dec 2026 20:00:00 +0000\r\nFrom: #{@owner.email}\r\n" \
          "To: #{@jane.email_address}\r\nSubject: The quote\r\nMessage-ID: <owner-11@example.com>\r\nDate: Tue, 08 Dec 2026 20:00:00 +0000\r\n\r\n" \
          "Please send Pat the quote.\r\n")
        assert_includes @told.last["content"], "This is your owner’s own email: tell her “you asked me to…”, never “an email from” her address.", "her assistant reads it as her owner's own mail"

        card = calls("c-owner-send", "send_email", "to" => [ STRANGER ], "subject" => "Your quote", "body" => "Here it is.")
        perform_enqueued_jobs
        assert card.reload.awaiting_person?, "mail to someone else went without her yes"
      end
    end

    assert_outbound mail: [ card_notice ]
  end

  test "row 11: mail from her address that fails DMARC is not read as her own" do
    with_setting(:mail, :authserv_id, RECEIVER) do
      travel_to(NOON) do
        receive_inbound_email_from_source("Authentication-Results: #{RECEIVER}; dmarc=fail header.from=#{@owner.email.split("@").last}\r\n" \
          "Received: from outbound.example.org by #{RECEIVER}; Tue, 8 Dec 2026 20:00:00 +0000\r\nFrom: #{@owner.email}\r\n" \
          "To: #{@jane.email_address}\r\nSubject: The quote\r\nMessage-ID: <owner-12@example.com>\r\nDate: Tue, 08 Dec 2026 20:00:00 +0000\r\n\r\n" \
          "Please send Pat the quote.\r\n")
        assert_not_includes @told.last["content"], ReceivedMail::OWNERS_OWN, "a forged From read as her owner's own mail"
      end
    end
  end

  test "row 11: her own verified mail reaches her trusted, not as someone else's" do
    told = owners_mail(result: "pass")

    assert_no_match(/written by someone else/, told)
    assert_includes told, ReceivedMail::OWNERS_OWN
  end

  test "row 11: her address failing verification is still someone else's, as is mail she only found, or from two senders" do
    assert_match(/written by someone else/, owners_mail(result: "fail", id: "12b"), "failed DMARC")
    assert_match(/written by someone else/, owners_mail(result: "pass", id: "12c", from: "#{@owner.email}, #{STRANGER}"), "two From addresses")

    raw = owner_source(result: "pass", id: "12d", from: @owner.email)
    with_setting(:mail, :authserv_id, RECEIVER) do
      travel_to(NOON) { ReceivedMail.new(Mail.new(raw), message_id: "owner-12d@example.com", found_in: [ @owner.email, "INBOX" ]).deliver_to(@jane) }
    end
    assert_match(/written by someone else/, @told.last["content"], "found in an inbox she reads")
  end

  private
    # Her owner's address mailing her, as the receiving server reported it (`result`: dmarc pass or fail):
    # what she was told of it.
    def owners_mail(result:, id: "12a", from: @owner.email)
      with_setting(:mail, :authserv_id, RECEIVER) { travel_to(NOON) { receive_inbound_email_from_source(owner_source(result:, id:, from:)) } }
      @told.last["content"]
    end

    def owner_source(result:, id:, from:)
      "Authentication-Results: #{RECEIVER}; dmarc=#{result} header.from=#{@owner.email.split("@").last}\r\n" \
        "Received: from outbound.example.org by #{RECEIVER}; Tue, 8 Dec 2026 20:00:00 +0000\r\nFrom: #{from}\r\n" \
        "To: #{@jane.email_address}\r\nSubject: The quote\r\nMessage-ID: <owner-#{id}@example.com>\r\nDate: Tue, 08 Dec 2026 20:00:00 +0000\r\n\r\n" \
        "Please send Pat the quote.\r\n"
    end

    # Mail from `from` to her own address, taken by the mailbox as it would be.
    def mail_from(from, subject:, message_id:, body: "Hi Jane.")
      receive_inbound_email_from_mail(from: from, to: @jane.email_address, subject: subject, body: body, message_id: message_id)
      assert @told.any?, "her thread heard nothing of #{from}'s mail"
    end

    # A stranger writes, and she drafts a reply that waits on her owner's card.
    def stranger_asks_and_she_drafts
      mail_from("Pat <#{STRANGER}>", subject: "Your quote", message_id: "stranger-1@example.com")
      card = calls("c-stranger", "send_email", stranger_reply)
      perform_enqueued_jobs
      assert card.reload.awaiting_person?, "mail to a stranger went without her owner's yes"
      card
    end

    def stranger_reply
      { "to" => [ STRANGER ], "subject" => "Re: Your quote", "body" => "Thursday works.", "in_reply_to" => "stranger-1@example.com" }
    end

    # Her run on the last message ends in `reply` (Conversation#answer_back).
    def run_ends(reply, tool_call: nil)
      request_id = @conversation.submissions.order(:id).last&.request_id
      assistant = { id: "a-2", entryId: 2, role: "assistant", content: reply }
      assistant[:toolCalls] = [ { id: tool_call, name: "send_email" } ] if tool_call
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [
        { id: "u-1", entryId: 1, role: "user", content: "[Email]", requestId: request_id }, assistant ], cursor: nil, more: false }.to_json)
      conversation = @conversation.reload
      conversation.receive_frame(seq: 1, busy: true, tail: reply, failure: nil)
      perform_enqueued_jobs { conversation.receive_frame(seq: 2, busy: false, tail: "", failure: nil) }
      conversation.receive_frame(seq: 3, busy: false, tail: "", failure: nil)
    end

    def calls(call_id, tool, arguments)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: call_id)
    end

    # Her owner is told a card waits: by email, since she has no confirmed cell.
    def card_notice = { to: @owner.email, body: /send email/i }

    def assert_no_cards
      assert_empty @conversation.invocations.reload.select(&:awaiting_person?), "a card waits"
    end
end
