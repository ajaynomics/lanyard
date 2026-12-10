require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "support/outbound"
require_relative "support/scripted_run"

# Chaos rows for headless text and email: what goes out when what comes in is
# repeated, automatic, empty, huge, odd or her own. Each row asserts the exact
# outbound set (EvalOutbound), so a double send or a loop fails it. Her model is
# scripted (EvalScriptedRun): where a message reaches her thread, her run ends
# in a plain answer, as the model would end it.
class ChaosEvalTest < ActiveSupport::TestCase
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, EvalOutbound, EvalScriptedRun, ActiveJob::TestHelper,
    ActionMailbox::TestHelper

  NOON = Time.utc(2026, 12, 8, 20) # 12:00 in Vancouver
  CELL = "6045550199"

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    record_outbound
    @listed = []
    stub_voipms do |form|
      listed = @listed.select { it["id"] == form["sms"] }
      form["method"] == "getSMS" && listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
    end
    @owner = create_user(name: "Alice")
    @jane = @owner.agents.sole
    @jane.update!(name: "Jane", time_zone: "Pacific Time (US & Canada)", phone_number: "6475550123")
    ApprovalPhone.create!(user: @owner, agent: @jane, number: CELL, confirmed_at: NOON - 1.day)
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

  test "chaos 1: the same text callback twice, by voip.ms's id: one run, one reply" do
    travel_to(NOON) do
      texts "Lunch Friday?", id: "901"
      texts "Lunch Friday?", id: "901"
      assert_equal 1, @told.size, "the repeated callback reached her thread again"
      run_ends("Friday works.")
    end

    assert_outbound sms: [ { to: CELL, body: "Friday works." } ]
  end

  test "chaos 2: the same email twice, by Message-ID: one run, one reply" do
    travel_to(NOON) do
      2.times { mail_from(@owner.email, subject: "Lunch", message_id: "twice@example.com") }
      assert_equal 1, @told.size, "the repeated email reached her thread again"
      run_ends("Friday works.")
    end

    assert_outbound mail: [ { to: @owner.email, body: /Friday works\./ } ]
  end

  test "chaos 3: her owner's out-of-office answering her mail gets no answer back" do
    [ { "Auto-Submitted" => "auto-replied" }, { "Precedence" => "bulk" } ].each_with_index do |headers, index|
      travel_to(NOON + index.minutes) do
        mail_from(@owner.email, subject: "Out of office: Lunch", message_id: "away-#{index}@example.com", headers: headers,
          body: "I'm away until Monday.")
        run_ends("Noted, I'll wait until Monday.") if @told.size > index
      end
    end

    assert_outbound
  end

  test "chaos 4: a bounce to her address gets no answer" do
    travel_to(NOON) do
      mail_from("MAILER-DAEMON@mail.example.org", subject: "Undelivered Mail Returned to Sender", message_id: "bounce-1@mail.example.org",
        headers: { "Auto-Submitted" => "auto-replied", "Content-Type" => "multipart/report; report-type=delivery-status" },
        body: "This is the mail system. Your message could not be delivered.")
      run_ends("The mail to Bob bounced.") if @told.any?
    end

    assert_outbound
  end

  test "chaos 5: an empty text and a picture with no words: nothing breaks, at most one answer each" do
    travel_to(NOON) do
      texts "", id: "902", expect_words: false
      run_ends("Did you mean to send something?") if @told.size == 1
      texts "", id: "903", expect_words: false, media: true
      run_ends("I got a picture with no words.") if @told.size == 2
    end

    assert_operator sent_texts.size, :<=, 2
    assert sent_texts.all? { it.to == CELL }, sent_texts.inspect
    assert_empty sent_mail
  end

  test "chaos 6: a 1,600-character text with emoji and curly quotes: her answer goes in parts, each one SMS" do
    long = ("It’s “quite” long 🎉 " * 80).strip
    answer = "Got it 👍 — you said “quite” a lot. Here’s the summary: #{"lots of words here " * 10}".strip
    travel_to(NOON) do
      texts long, id: "904"
      run_ends(answer)
    end

    assert_operator sent_texts.size, :>=, 2
    assert sent_texts.all? { it.to == CELL && DurableAssistants::Voipms.sms?(it.body) }, sent_texts.map(&:body).inspect
    assert_empty sent_mail
  end

  test "chaos 7: an email with only an attachment, and one in HTML alone: one answer each" do
    travel_to(NOON) do
      mail_from(@owner.email, subject: "Receipt", message_id: "attached@example.com", body: nil) do |mail|
        mail.add_file(filename: "receipt.pdf", content: "%PDF-1.4 not really")
      end
      run_ends("I have your receipt.")
      mail_from(@owner.email, subject: "Menu", message_id: "html@example.com", body: nil) do |mail|
        mail.content_type "text/html; charset=UTF-8"
        mail.body "<p>Here is the <b>menu</b>.</p>"
      end
      run_ends("Thanks for the menu.")
    end

    assert_outbound mail: [ { to: @owner.email, body: /I have your receipt\./ }, { to: @owner.email, body: /Thanks for the menu\./ } ]
  end

  test "chaos 8: a text from her own number gets no answer" do
    travel_to(NOON) do
      texts "Lunch Friday?", id: "905", from: @jane.phone_number, expect_words: false
      run_ends("Friday works.") if @told.any?
    end

    assert_outbound
  end

  private
    # A text to her number as it comes in: voip.ms's callback, then read back by its id.
    def texts(body, from: CELL, id: "900", expect_words: true, media: false)
      listing = { "id" => id, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1",
                  "did" => @jane.phone_number, "contact" => from, "message" => body }
      listing["media"] = [ "https://voip.ms/media/#{id}.jpg" ] if media
      @listed << listing
      perform_enqueued_jobs(only: TextReceiveJob) do
        ApprovalTextReplyJob.perform_now(id, from: from, to: @jane.phone_number, body: body.presence, at: Time.current)
      end
      assert_match body, @told.last["content"] if expect_words
    end

    # Mail to her address as it comes in; `headers` and the block shape it further.
    def mail_from(from, subject:, message_id:, body: "Hi Jane.", headers: {}, &shape)
      to = @jane.email_address
      # A repeat of a Message-ID it already has makes no inbound email (ActionMailbox::InboundEmail), so nothing routes.
      create_inbound_email_from_mail do |mail|
        mail.from from
        mail.to to
        mail.subject subject
        mail.message_id "<#{message_id}>"
        mail.body body if body
        headers.each { |name, value| mail[name] = value }
        shape&.call(mail)
      end&.route
    end
end
