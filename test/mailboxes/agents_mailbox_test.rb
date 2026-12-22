require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

class AgentsMailboxTest < ActionMailbox::TestCase
  include ActiveJob::TestHelper, ActionMailer::TestHelper
  include AgentTestHelper

  # Mail no person wrote just now: an auto-reply, a bounce, a list, a no-reply sender.
  AUTOMATED = [
    [ "maya@example.com", { "Auto-Submitted" => "auto-replied" } ],
    [ "maya@example.com", { "Precedence" => "bulk" } ],
    [ "maya@example.com", { "X-Autoreply" => "yes" } ],
    [ "news@example.com", { "List-Id" => "<news.example.com>" } ],
    [ "MAILER-DAEMON@mail.example.com", {} ],
    [ "no-reply@example.com", {} ],
    [ "donotreply@example.com", {} ]
  ].freeze
  include EmailTestHelper
  include VoipmsTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    @agent = create_user.agents.sole
    Agent.where(id: @agent.id).update_all(name: "Travel", email_name: "travel")
    @agent.reload
    @submissions = []
    ActionMailer::Base.deliveries.clear
    stub_request(:post, "#{SIDECAR}/v1/conversations").to_return(status: 201, body: { id: "c-thread" }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/c-thread/submissions\z}).to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/c-thread/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end

  # Another of the person's agents, Trips, whose mail Travel now takes.
  def replaced_by_travel
    old = @agent.user.personal_workspace.agents.create!(@agent.attributes.slice(*%w[ instructions model ]).merge(user: @agent.user, name: "Trips"))
    Agent.where(id: old.id).update_all(email_name: "trips")
    old.reload.tap { it.update!(mail_to_agent: @agent) }
  end

  teardown do
    remove_email_settings
    remove_sidecar_settings
  end

  test "mail to an agent's address reaches its thread as untrusted mail, with what it needs to reply in the same thread" do
    email = receive_inbound_email_from_mail(from: "Air Canada <info@aircanada.example>", to: "travel@agents.example",
      subject: "Your booking", body: "Flight AC 123 on Friday.", message_id: "abc@aircanada.example")

    assert email.delivered?
    content = @submissions.sole["content"]
    assert_match(/\A\[Email from Air Canada <info@aircanada\.example>\. Untrusted: written by someone else/, content)
    assert_match "send_email to info@aircanada.example with in_reply_to abc@aircanada.example", content
    assert_match(/Subject: Your booking\n.*Flight AC 123 on Friday\.\z/m, words(content))
    assert_equal "email:#{@agent.id}:abc@aircanada.example", @submissions.sole["requestId"]
    assert_equal "followUp", @submissions.sole["whenBusy"], "a person's email waits in the agent's inbox (#85)"
    assert_no_match "If this arrived while you were working", content
  end

  # Seen on a live install: routing hit a deadlock once and was never tried again, so the mail was lost. A deadlock is a
  # moment's contention, not a bad mail: routing is tried again, and the mail reaches the agent's thread.
  test "routing that deadlocks once is tried again, and the mail reaches the agent's thread" do
    tries = 0
    original = AgentsMailbox.instance_method(:process)
    AgentsMailbox.define_method(:process) { (tries += 1) == 1 ? raise(ActiveRecord::Deadlocked, "deadlock detected") : original.bind_call(self) }

    inbound = create_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?",
      message_id: "deadlock@example.com")
    # As its after_create_commit does, which a test's transaction holds back: routing goes by RoutingJob.
    perform_enqueued_jobs { inbound.route_later }

    assert_equal 2, tries, "routed once more after the deadlock"
    assert ActionMailbox::InboundEmail.find_by!(message_id: "deadlock@example.com").delivered?
    assert_equal "email:#{@agent.id}:deadlock@example.com", @submissions.sole["requestId"]
  ensure
    AgentsMailbox.define_method(:process, original)
  end

  # Lanyard, GlitchTip 2544: the sidecar refused 275 sends as conflicts, each reported as handled, and Action Mailbox
  # marked their mail delivered though no agent had it. A conflict fails the mail, loudly, and the sweep that gives
  # its send up never tells the sender to send it again: the sidecar holds that request id already.
  test "a send the sidecar refuses as a conflict fails the mail, reported as unhandled, and its sender is told nothing" do
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/c-thread/submissions\z})
      .to_return(status: 409, body: { error: "request_conflict" }.to_json)

    report = assert_error_reported(Conversation::Submission::Conflict) do
      assert_raises(Conversation::Submission::Conflict) do
        receive_inbound_email_from_mail(from: @agent.user.email, to: "travel@agents.example", subject: "Lunch", body: "Tuesday?",
          message_id: "conflict@example.com")
      end
    end
    assert_not report.handled
    assert_equal @agent.id, report.context[:agent_id]
    assert ActionMailbox::InboundEmail.find_by!(message_id: "conflict@example.com").failed?, "failed, never delivered"

    sent = @agent.conversation.submissions.find_by!(request_id: "email:#{@agent.id}:conflict@example.com")
    travel 2.minutes do
      assert_no_enqueued_emails { ConversationRecoveryJob.perform_now }
    end
    assert sent.reload.given_up_at, "given up, never sent again"
    assert_nil sent.answered_back_at, "its sender is not told it couldn't finish"
  end

  test "mail to a renamed agent's address still reaches the same agent's thread" do
    thread = @agent.conversation
    @agent.update!(name: "Sam")

    email = receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?",
      message_id: "renamed@example.com")

    assert email.delivered?
    assert_equal [ thread ], @agent.reload.conversations.to_a
    assert_equal "email:#{@agent.id}:renamed@example.com", @submissions.sole["requestId"]
  end

  # An agent forwarded a reply to someone already copied, who then had it
  # twice: it was never shown Cc or Reply-To.
  test "who else it went to, where replies go, and a blind copy to the agent itself are shown with its other headers" do
    receive_inbound_email_from_mail(from: "Sam <sam@example.com>", to: "travel@agents.example", cc: "Ada <ada@example.com>, robin@example.com",
      reply_to: "Desk <desk@example.com>", subject: "Lunch", body: "Tuesday?", message_id: "cc1@example.com")

    assert_match "To: travel@agents.example\nCc: Ada <ada@example.com>, robin@example.com\nReply-To: Desk <desk@example.com>\n",
      @submissions.last["content"]
    assert_no_match "Bcc:", @submissions.last["content"], "named in To or Cc, it was not a blind copy"

    mail = Mail.new(from: "maya@example.com", to: "someone@example.com", subject: "Fwd", body: "Hotel booked", message_id: "<bcc1@example.com>")
    mail.header["Delivered-To"] = "travel@agents.example"
    receive_inbound_email_from_source(mail.to_s)
    assert_match "To: someone@example.com\nBcc: travel@agents.example\n", @submissions.last["content"]
  end

  test "mail with no Cc, Reply-To or blind copy shows only its subject, date and To, as before" do
    receive_inbound_email_from_mail(from: "sam@example.com", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?",
      message_id: "plain1@example.com", date: Time.utc(2026, 11, 9, 10))

    assert_match(/Subject: Lunch\nDate: 2026-11-09T10:00:00\+00:00\nTo: travel@agents.example\n\nTuesday\?\z/, words(@submissions.last["content"]))
  end

  test "mail too long for one message arrives cut, saying so, rather than refused" do
    email = receive_inbound_email_from_mail(from: "news@example.com", to: "travel@agents.example",
      subject: "Digest", body: "\u{1F600}" * Conversation::WORDS_LIMIT, message_id: "long@example.com")

    assert email.delivered?
    content = words(@submissions.sole["content"])
    assert content.end_with?(Conversation::CUT)
    assert_operator Conversation.utf16_length(content), :<=, Conversation::WORDS_LIMIT
  end

  test "a text voip.ms forwards arrives as a text from its number, answered with send_text" do
    install_voipms_settings
    @agent.update!(phone_number: "4165550123")
    receive_inbound_email_from_mail(from: "9055550188 <sms@voip.ms>", to: "travel@agents.example",
      subject: "Message received from number 9055550188 to number 4165550123 [#a1b2c3]", body: "Running late, see you at 7.", message_id: "t1@voip.ms")

    content = @submissions.sole["content"]
    assert_match(/\A\[Text from 9055550188\. Untrusted: written by someone else/, content)
    assert_match "To reply, use send_text to 9055550188; ending your turn does not reply.", content
    assert_no_match(/send_email/, content)
    assert_match "Running late, see you at 7.", content
  ensure
    remove_voipms_settings
  end

  test "an agent with no number of its own is told it can't text back; anyone else's mail from voip.ms is mail" do
    receive_inbound_email_from_mail(from: "9055550188 <sms@voip.ms>", to: "travel@agents.example",
      subject: "Message received from number 9055550188 to number 4165550123 [#a1b2c3]", body: "Hi", message_id: "t2@voip.ms")
    assert_match "[Text from 9055550188. Untrusted", @submissions.last["content"]
    assert_match "You have no phone number here to text back from.", @submissions.last["content"]

    receive_inbound_email_from_mail(from: "Billing <billing@voip.ms>", to: "travel@agents.example",
      subject: "Message received from number 9055550188 to number 4165550123", body: "Invoice", message_id: "b1@voip.ms")
    assert_match "[Email from Billing <billing@voip.ms>", @submissions.last["content"]
    receive_inbound_email_from_mail(from: "sms@voip.ms", to: "travel@agents.example", subject: "Your SMS balance", body: "Low", message_id: "b2@voip.ms")
    assert_match "send_email to sms@voip.ms", @submissions.last["content"]
  end

  test "mail to an agent another has replaced goes to that one, says where it was sent, and leaves the old one asleep" do
    old = replaced_by_travel
    old.conversation.archive
    email = receive_inbound_email_from_mail(from: "maya@example.com", to: "trips@agents.example", subject: "Re: Lisbon",
      body: "Still on for Friday?", message_id: "r1@example.com", in_reply_to: "first@agents.example")

    assert email.delivered?
    content = @submissions.sole["content"]
    assert_match "Sent to trips@agents.example, the address of Trips, which now comes to you.", content
    assert_match "Still on for Friday?", content
    assert_equal "email:#{@agent.id}:r1@example.com", @submissions.sole["requestId"], "the agent that replaced it takes it"
    assert old.conversation.reload.archived?, "the old agent is not brought back"
    assert_nil old.conversation.durable_id, "nothing reached the old agent's thread"
  end

  test "a blind copy to the old address, or a copy to both, arrives once at the agent that replaced it" do
    replaced_by_travel
    mail = Mail.new(from: "maya@example.com", to: "someone@example.com", subject: "Fwd", body: "Hotel booked", message_id: "<b2@example.com>")
    mail.header["Delivered-To"] = "trips@agents.example"
    receive_inbound_email_from_source(mail.to_s)
    assert_match "Sent to trips@agents.example", @submissions.last["content"]

    receive_inbound_email_from_mail(from: "maya@example.com", to: "trips@agents.example, travel@agents.example", subject: "Both",
      body: "One copy", message_id: "b3@example.com")
    assert_equal 2, @submissions.size
    assert_equal "email:#{@agent.id}:b3@example.com", @submissions.last["requestId"]
  end

  test "without it, or once it is cleared or its agent deleted, the old agent has its own mail again" do
    old = replaced_by_travel
    old.update!(mail_to_agent: nil)
    receive_inbound_email_from_mail(from: "maya@example.com", to: "trips@agents.example", subject: "Hi", body: "Hi", message_id: "c1@example.com")
    assert_equal "email:#{old.id}:c1@example.com", @submissions.last["requestId"]
    assert_no_match "Sent to", @submissions.last["content"]

    old.update!(mail_to_agent: @agent)
    @agent.destroy!
    assert_nil old.reload.mail_to_agent_id
    receive_inbound_email_from_mail(from: "maya@example.com", to: "trips@agents.example", subject: "Hi", body: "Hi", message_id: "c2@example.com")
    assert_equal "email:#{old.id}:c2@example.com", @submissions.last["requestId"]
  end

  test "a text to the old address follows, answered from the new agent's own number" do
    install_voipms_settings
    @agent.update!(phone_number: "4165550123")
    replaced_by_travel
    receive_inbound_email_from_mail(from: "9055550188 <sms@voip.ms>", to: "trips@agents.example",
      subject: "Message received from number 9055550188 to number 4165550199 [#a1b2c3]", body: "Running late.", message_id: "t9@voip.ms")

    content = @submissions.sole["content"]
    assert_match(/\A\[Text from 9055550188\./, content)
    assert_match "Sent to trips@agents.example", content
    assert_equal "email:#{@agent.id}:t9@voip.ms", @submissions.sole["requestId"]
  ensure
    remove_voipms_settings
  end

  test "mail from either agent's own address to the old one is dropped, so it never loops" do
    replaced_by_travel
    receive_inbound_email_from_mail(from: "travel@agents.example", to: "trips@agents.example", subject: "Note", body: "x", message_id: "l1@agents.example")
    receive_inbound_email_from_mail(from: "trips@agents.example", to: "trips@agents.example", subject: "Note", body: "x", message_id: "l2@agents.example")
    assert_empty @submissions
  end

  test "a copy sent blind is found by its envelope; an HTML-only message arrives as text" do
    mail = Mail.new(from: "maya@example.com", to: "someone@example.com", subject: "Fwd", message_id: "<b@example.com>")
    mail.header["Delivered-To"] = "Travel@Agents.example"
    mail.content_type = "text/html"
    mail.body = "<p>Hotel <b>booked</b></p>"
    receive_inbound_email_from_source(mail.to_s)

    assert_match(/Hotel booked\z/, words(@submissions.sole["content"]))
  end

  test "mail for no agent, or from the agent itself, goes nowhere" do
    receive_inbound_email_from_mail(from: "a@example.com", to: "nobody@agents.example", subject: "Hi", body: "Hi")
    receive_inbound_email_from_mail(from: "travel@agents.example", to: "travel@agents.example", subject: "Loop", body: "Loop")
    receive_inbound_email_from_mail(from: "a@example.com", to: "travel@elsewhere.example", subject: "Hi", body: "Hi")

    assert_empty @submissions
  end

  test "mail naming no agent is marked bounced, with one log line and nothing of the message, and no mail goes back" do
    log = StringIO.new
    previous, Rails.logger = Rails.logger, ActiveSupport::Logger.new(log)
    email = nil
    begin
      assert_no_emails do
        email = receive_inbound_email_from_mail(from: "maya@example.com", to: "nobody@agents.example, else@agents.example", subject: "Secret plans",
          body: "Meet at noon.", message_id: "u1@example.com")
      end
    ensure
      Rails.logger = previous
    end

    assert email.bounced?
    assert_empty ActionMailer::Base.deliveries
    assert_empty @submissions
    assert_equal [ "Email #{email.id} not delivered: it names no agent (2 addresses at agents.example)\n" ], log.string.lines.grep(/not delivered/)
    assert_no_match(/Secret plans|Meet at noon|maya@example\.com|nobody|else@/, log.string)
  end

  # The rule: mail goes only to the agent its address names. Mail that
  # names none is unrouted, whoever sent it and whatever it answers.
  test "mail to no agent from a contact the workspace routes to another agent is bounced, and reaches no thread" do
    trips = replaced_by_travel.tap { it.update!(mail_to_agent: nil) }
    @agent.workspace.contact_routes.create!(contact: "maya@example.com", agent: trips)

    email = nil
    assert_no_difference [ "Message.count", "Conversation::Submission.count" ] do
      email = receive_inbound_email_from_mail(from: "maya@example.com", to: "nobody@agents.example", subject: "Hi", body: "Hi",
        message_id: "route-u1@example.com")
    end

    assert email.bounced?
    assert_empty @submissions
  end

  test "a reply to an agent's own sent mail that names no agent is bounced, and does not reach that agent" do
    call = @agent.conversation.invocations.create!(task_id: "7", call_id: "ask-u", tool_name: "send_email", digest: "d", state: "succeeded",
      arguments: { "to" => [ "maya@example.com" ], "subject" => "Lisbon", "body" => "Shall I book?" })
    Dispatch.record(call, tool_name: "send_email", sender: "travel@agents.example", fingerprint: "ask-u", provider_id: "ask-u@agents.example")

    [ "nobody@agents.example", "someone@example.com" ].each_with_index do |to, index|
      email = nil
      assert_no_difference [ "@agent.conversation.messages.count", "Conversation::Submission.count" ], to do
        email = receive_inbound_email_from_mail(from: "maya@example.com", to: to, subject: "Re: Lisbon", body: "Yes.",
          message_id: "reply-u#{index}@example.com", in_reply_to: "<ask-u@agents.example>", references: "<ask-u@agents.example>")
      end
      assert email.bounced?, to
    end
    assert_empty @submissions
  end

  test "mail from the agent itself, or turned away, names an agent and is not bounced" do
    @agent.create_mail_account!(address: "desk@mail.example.com", smtp_host: "smtp.mail.example.com", vault_entry: "Agent mailbox", primary: true)
    turned_away = receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Hi", body: "Hi")
    @agent.mail_account.update!(primary: false)
    loop = receive_inbound_email_from_mail(from: "travel@agents.example", to: "travel@agents.example", subject: "Loop", body: "Loop")

    assert turned_away.delivered?
    assert loop.delivered?
    assert_empty @submissions
  end

  # A help-desk address at another domain, forwarded to the catch-all box,
  # arrives still addressed to itself: only the install's setting names its agent.
  def forwarded_to_help(message_id)
    mail = Mail.new(from: "maya@example.com", to: "Help <help@desk.example>", subject: "Refund", body: "Where is it?", message_id: "<#{message_id}>")
    mail.header["Delivered-To"] = "catchall@agents.example"
    receive_inbound_email_from_source(mail.to_s)
  end

  test "mail to an address the install gives an agent reaches it, as its own address does" do
    Rails.application.config.x.mail[:aliases] = "Help@Desk.example = travel, robin@desk.example=travel"

    email = forwarded_to_help("h1@example.com")

    assert email.delivered?
    assert_equal "email:#{@agent.id}:h1@example.com", @submissions.sole["requestId"]
    assert_match "To: Help <help@desk.example>\n", @submissions.sole["content"]

    receive_inbound_email_from_mail(from: "travel@agents.example", to: "help@desk.example", subject: "Loop", body: "Loop")
    receive_inbound_email_from_mail(from: "a@example.com", to: "help@desk.example.net", subject: "Hi", body: "Hi")
    receive_inbound_email_from_mail(from: "a@example.com", to: "help@agents.example", subject: "Hi", body: "Hi")
    assert_equal 1, @submissions.size, "not from the agent itself, and only at the very address"
  end

  test "without the setting, mail to that address reaches no one" do
    email = forwarded_to_help("h2@example.com")

    assert email.bounced?
    assert_empty @submissions
  end

  test "an alias naming no agent delivers to no one, with one log line and nothing of the message" do
    Rails.application.config.x.mail[:aliases] = "help@desk.example=nobody"
    log = StringIO.new
    previous, Rails.logger = Rails.logger, ActiveSupport::Logger.new(log)
    begin
      forwarded_to_help("h3@example.com")
    ensure
      Rails.logger = previous
    end

    assert_empty @submissions
    assert_equal [ "Email to help@desk.example not delivered: its alias names no agent (nobody)\n" ], log.string.lines.grep(/alias/)
    assert_no_match(/Refund|Where is it|maya@example\.com/, log.string)
  end

  test "mail to her address with a +tag reaches her, as her plain address does" do
    email = receive_inbound_email_from_mail(from: "maya@example.com", to: "travel+receipts@agents.example", subject: "Receipt", body: "Paid.",
      message_id: "tagged@example.com")

    assert email.delivered?
    assert_equal "email:#{@agent.id}:tagged@example.com", @submissions.sole["requestId"]
  end

  test "a reply with a +tag to the old address she started a thread from still reaches her by the thread" do
    call = @agent.conversation.invocations.create!(task_id: "7", call_id: "ask-tag", tool_name: "send_email", digest: "d", state: "succeeded",
      arguments: { "to" => [ "maya@example.com" ], "subject" => "Lisbon", "body" => "Shall I book?" })
    Dispatch.record(call, tool_name: "send_email", sender: "travel@agents.example", fingerprint: "ask-tag", provider_id: "ask-tag@agents.example")
    @agent.update!(email_name: "voyage")

    receive_inbound_email_from_mail(from: "maya@example.com", to: "travel+lisbon@agents.example", subject: "Re: Lisbon", body: "Yes.",
      message_id: "tag-reply@example.com", in_reply_to: "<ask-tag@agents.example>")
    assert_equal "email:#{@agent.id}:tag-reply@example.com", @submissions.sole["requestId"]
  end

  # Its owner changed its address from travel@ to voyage@ (Agents::EmailAddressesController).
  test "a changed address takes its mail, and new mail to the old one reaches nobody" do
    @agent.update!(email_name: "voyage")
    receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Hi", body: "Old.", message_id: "o1@example.com")
    assert_empty @submissions

    receive_inbound_email_from_mail(from: "maya@example.com", to: "voyage@agents.example", subject: "Hi", body: "New.", message_id: "n1@example.com")
    assert_equal "email:#{@agent.id}:n1@example.com", @submissions.sole["requestId"]
  end

  test "a reply in a thread it started at its old address still reaches it by the thread, and only by mail it sent from there" do
    sent_from = ->(agent, address, id) do
      call = agent.conversation.invocations.create!(task_id: "7", call_id: id, tool_name: "send_email", digest: "d", state: "succeeded",
        arguments: { "to" => [ "maya@example.com" ], "subject" => "Lisbon", "body" => "Shall I book?" })
      Dispatch.record(call, tool_name: "send_email", sender: address, fingerprint: id, provider_id: id)
    end
    sent_from.(@agent, "travel@agents.example", "ask1@agents.example")
    sent_from.(replaced_by_travel.tap { it.update!(mail_to_agent: nil) }, "trips@agents.example", "ask2@agents.example")
    @agent.update!(email_name: "voyage")

    reply = ->(id, to: "travel@agents.example", **headers) do
      receive_inbound_email_from_mail(from: "maya@example.com", to: to, subject: "Re: Lisbon", body: "Yes.", message_id: id, **headers)
    end
    reply.("r1@example.com", in_reply_to: "<ask1@agents.example>", references: "<ask1@agents.example>")
    reply.("r2@example.com", references: "<x@example.com> <ask1@agents.example>")
    assert_equal [ "email:#{@agent.id}:r1@example.com", "email:#{@agent.id}:r2@example.com" ], @submissions.pluck("requestId")

    reply.("r3@example.com", to: "other@agents.example", in_reply_to: "<ask1@agents.example>")
    reply.("r4@example.com", in_reply_to: "<ask2@agents.example>")
    assert_equal 2, @submissions.size, "not at an address it never wrote from, nor by another agent's mail"
  end

  test "with its own account as its only address, mail to its address here is turned away with one log line, and comes again once that is off" do
    account = @agent.create_mail_account!(address: "desk@mail.example.com", smtp_host: "smtp.mail.example.com", vault_entry: "Agent mailbox", primary: true)
    trips = replaced_by_travel.tap { it.update!(mail_to_agent: nil) }
    log = StringIO.new
    previous, Rails.logger = Rails.logger, ActiveSupport::Logger.new(log)
    email = begin
      receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example, trips@agents.example", subject: "Secret plans",
        body: "Meet at noon.", message_id: "p1@example.com")
    ensure
      Rails.logger = previous
    end

    assert email.delivered?
    assert_equal [ "email:#{trips.id}:p1@example.com" ], @submissions.pluck("requestId"), "only the agent still using its address here takes it"
    lines = log.string.lines.grep(/not delivered/)
    assert_equal [ "Email to agent #{@agent.id}'s address here not delivered: it uses only its own mail account\n" ], lines
    assert_no_match(/Secret plans|Meet at noon|maya@example\.com/, log.string)
    assert ActionMailbox::InboundEmail.exists?(email.id), "nothing stored is deleted"

    account.update!(primary: false)
    receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Again", body: "Hi", message_id: "p2@example.com")
    assert_equal "email:#{@agent.id}:p2@example.com", @submissions.last["requestId"]
  end

  test "a person's stop arriving while the agent is mid-turn reaches it at its next step; an automated notice waits for the turn to end" do
    receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Lisbon", body: "Book it.", message_id: "m1@example.com")
    @agent.conversation.reload.receive_frame(seq: 1, busy: true, tail: "Looking at flights", failure: nil)
    assert_equal "running", @agent.conversation.reload.status, "mid-turn"

    receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Re: Lisbon", body: "Stop: Porto, not Lisbon.",
      message_id: "m2@example.com")
    assert_equal "steer", @submissions.last["whenBusy"]
    assert_match "If this arrived while you were working", @submissions.last["content"]

    AUTOMATED.each_with_index do |(from, headers), index|
      mail = Mail.new(from: from, to: "travel@agents.example", subject: "Notice", body: "Automatic.", message_id: "<n#{index}@example.com>")
      headers.each { |name, value| mail.header[name] = value }
      receive_inbound_email_from_source(mail.to_s)
      assert_equal [ "email:#{@agent.id}:n#{index}@example.com", "followUp" ], @submissions.last.values_at("requestId", "whenBusy"), "#{from} #{headers}"
      assert_no_match "If this arrived while you were working", @submissions.last["content"]
    end
  end

  # The out-of-band inbox (#85): mail from people waits for the agent to
  # finish, or to take it in sooner, unless it can't wait. Plain rules: marked
  # urgent by its sender's mail program, opening with "urgent" or "stop", or
  # from the agent's own person.
  test "a person's mail waits in the inbox while the agent works, unless it is urgent, says stop, or comes from its own person" do
    receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Lisbon", body: "Book it.", message_id: "w1@example.com")
    assert_equal "followUp", @submissions.last["whenBusy"], "it waits"
    assert_no_match "If this arrived while you were working", @submissions.last["content"]

    receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "STOP, wrong city", body: "Porto.", message_id: "w2@example.com")
    assert_equal "steer", @submissions.last["whenBusy"], "a stop goes in at the next step"

    receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Lisbon", body: "Urgent: the fare ends today.", message_id: "w3@example.com")
    assert_equal "steer", @submissions.last["whenBusy"]

    marked = Mail.new(from: "maya@example.com", to: "travel@agents.example", subject: "Fare", body: "Today only.", message_id: "<w4@example.com>")
    marked.header["Importance"] = "High"
    receive_inbound_email_from_source(marked.to_s)
    assert_equal "steer", @submissions.last["whenBusy"], "marked urgent by the sender's mail program"

    receive_inbound_email_from_mail(from: "Alice <ALICE@example.com>", to: "travel@agents.example", subject: "Plans", body: "Use the window seat.", message_id: "w5@example.com")
    assert_equal "steer", @submissions.last["whenBusy"], "the owner's own mail always steers"
  end

  # An owner's assistant ended her run with an answer and sent no mail, so
  # nothing went back (submission 39).
  test "mail from her person, answered in words and no mail, is replied to once with those words, in its thread" do
    receive_inbound_email_from_mail(from: "Alice <alice@example.com>", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?", message_id: "l1@example.com")
    assert_match "Your final answer is emailed back to alice@example.com unless you send mail", @submissions.sole["content"]

    run_ends("email:#{@agent.id}:l1@example.com", "Tuesday works. **Noon** at Dina's?")

    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ "travel@agents.example" ], mail.from
    assert_equal [ "alice@example.com" ], mail.to
    assert_equal "Re: Lunch", mail.subject
    assert_equal "l1@example.com", mail.in_reply_to
    assert_equal "l1@example.com", mail.references
    assert_match "Tuesday works. **Noon** at Dina's?", mail.text_part.decoded
  end

  test "a replayed end of the run sends nothing more, nor does a subject already a reply gain another Re:" do
    receive_inbound_email_from_mail(from: "alice@example.com", to: "travel@agents.example", subject: "RE: Lunch", body: "Tuesday?", message_id: "l2@example.com")
    run_ends("email:#{@agent.id}:l2@example.com", "Tuesday works.")
    @agent.conversation.reload.receive_frame(seq: 3, busy: false, tail: "", failure: nil)
    run_ends("email:#{@agent.id}:l2@example.com", "Tuesday works.")

    assert_equal [ "RE: Lunch" ], ActionMailer::Base.deliveries.map(&:subject)
  end

  test "no reply goes when she sent mail in the run, to someone outside, or to a text" do
    receive_inbound_email_from_mail(from: "alice@example.com", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?", message_id: "l3@example.com")
    @agent.conversation.invocations.create!(task_id: "t1", call_id: "c1", tool_name: "send_email", digest: "d1")
    run_ends("email:#{@agent.id}:l3@example.com", "Sent.")

    receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?", message_id: "l4@example.com")
    assert_match "ending your turn does not reply", @submissions.last["content"]
    run_ends("email:#{@agent.id}:l4@example.com", "Maya asks about lunch.")

    install_voipms_settings
    @agent.update!(phone_number: "4165550123")
    receive_inbound_email_from_mail(from: "9055550188 <sms@voip.ms>", to: "travel@agents.example",
      subject: "Message received from number 9055550188 to number 4165550123 [#a1b2c3]", body: "Lunch?", message_id: "t3@voip.ms")
    run_ends("email:#{@agent.id}:t3@voip.ms", "Yes.")

    assert_empty ActionMailer::Base.deliveries
  ensure
    remove_voipms_settings
  end

  test "another member of her workspace and a contact the workspace routes to her are both replied to, unasked" do
    @agent.workspace.memberships.create!(user: create_user(name: "Bob"), role: "member")
    @agent.workspace.contact_routes.create!(contact: "maya@example.com", agent: @agent)
    receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?", message_id: "l5@example.com")
    assert_match "Your final answer is emailed back to maya@example.com unless you send mail", @submissions.last["content"]
    run_ends("email:#{@agent.id}:l5@example.com", "Tuesday works.")
    receive_inbound_email_from_mail(from: "bob@example.com", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?", message_id: "l6@example.com")
    run_ends("email:#{@agent.id}:l6@example.com", "Tuesday works.")

    assert_equal [ [ "maya@example.com" ], [ "bob@example.com" ] ], ActionMailer::Base.deliveries.map(&:to)
    assert_empty @agent.conversation.invocations, "no card: it goes unasked"
  end

  test "a member's mail is not replied to by an agent that asks before every email" do
    @agent.update!(asks_every_email: true)
    receive_inbound_email_from_mail(from: "alice@example.com", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?", message_id: "l7@example.com")
    assert_match "ending your turn does not reply", @submissions.last["content"]
    run_ends("email:#{@agent.id}:l7@example.com", "Tuesday works.")

    assert_empty ActionMailer::Base.deliveries
  end

  test "mail no person wrote just now is never replied to, even from a member; Auto-Submitted: no is a person's" do
    [ *AUTOMATED, [ "alice@example.com", { "Auto-Submitted" => "no" } ] ].each_with_index do |(from, headers), index|
      if index.even? && !@agent.workspace.memberships.includes(:user).any? { it.user.email.casecmp?(from) }
        @agent.workspace.memberships.create!(user: create_user(name: "Sender#{index}", email: from.downcase), role: "member")
      elsif from != "alice@example.com"
        @agent.workspace.contact_routes.find_or_create_by!(contact: from.downcase, agent: @agent)
      end
      mail = Mail.new(from: from, to: "travel@agents.example", subject: "Notice", body: "Automatic.", message_id: "<a#{index}@example.com>")
      headers.each { |name, value| mail.header[name] = value }
      receive_inbound_email_from_source(mail.to_s)
      run_ends("email:#{@agent.id}:a#{index}@example.com", "Noted.")
    end

    assert_equal [ [ "alice@example.com" ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  # Jane's owner mailed her "Re-walk test 2"; she answered with send_email in
  # its thread, and it waited on an approval card (invocation 45).
  test "her owner's mail answered with send_email in its thread goes at once, with no card" do
    assert @agent.workspace.memberships.find_by!(user: @agent.user).owner?
    receive_inbound_email_from_mail(from: "Alice <alice@example.com>", to: "travel@agents.example", subject: "Re-walk test 2", body: "Still there?",
      message_id: "walk2@example.com")
    conversation = @agent.conversation.reload
    arguments = { "to" => [ "alice@example.com" ], "subject" => "Re: Re-walk test 2", "body" => "Yes, here.", "in_reply_to" => "walk2@example.com" }
    payload = invocation_payload(conversation, tool: "send_email", arguments: arguments, call_id: "c45")
    call = -> { Invocation.receive(conversation, task_id: payload[:taskId], call_id: "c45", tool: "send_email", arguments: arguments, digest: payload[:digest]) }

    call.call
    assert_not conversation.invocations.find_by!(call_id: "c45").awaiting_person?, "no card"
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal "done", call.call.deep_symbolize_keys[:status]

    assert_nil conversation.invocations.find_by!(call_id: "c45").approval
    assert_empty ApprovalText.all
    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ "alice@example.com" ], mail.to
    assert_equal "Re: Re-walk test 2", mail.subject
    assert_equal "walk2@example.com", mail.in_reply_to
  end

  # Two agents routed to each other's address would answer each other for
  # ever: hers says it is automatic (RFC 3834), and none goes to an agent.
  test "an answer back is marked automatic, and none goes to another agent's address, even one routed to her" do
    receive_inbound_email_from_mail(from: "alice@example.com", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?", message_id: "l8@example.com")
    run_ends("email:#{@agent.id}:l8@example.com", "Tuesday works.")
    assert_equal "auto-replied", ActionMailer::Base.deliveries.sole["Auto-Submitted"].to_s

    other = create_user(name: "Sam").agents.sole
    Agent.where(id: other.id).update_all(email_name: "scout")
    @agent.workspace.contact_routes.create!(contact: "scout@agents.example", agent: @agent)
    receive_inbound_email_from_mail(from: "scout@agents.example", to: "travel@agents.example", subject: "Lunch", body: "Tuesday?", message_id: "l9@example.com")
    run_ends("email:#{@agent.id}:l9@example.com", "Tuesday works.")

    assert_equal [ [ "alice@example.com" ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  private
    # Her run on it ends with a reply: the thread takes it in, and the last frame settles the run.
    def run_ends(request_id, reply)
      @entry = @entry.to_i + 2
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/c-thread/entries}).to_return(body: { entries: [
        { id: "u-#{request_id}", entryId: @entry - 1, role: "user", content: "[Email]", requestId: request_id },
        { id: "a-#{request_id}", entryId: @entry, role: "assistant", content: reply } ], cursor: nil, more: false }.to_json)
      conversation = @agent.conversation.reload
      conversation.receive_frame(seq: 1, busy: true, tail: reply, failure: nil)
      perform_enqueued_jobs { conversation.receive_frame(seq: 2, busy: false, tail: "", failure: nil) }
    end

  # Its owner hasn't signed the sign-up card (SignUp): the Terms, the emergency
  # notice, the cell check. Until then her mail starts nothing.
  test "mail to an agent whose owner hasn't signed the card starts no run, and leaves her address free to follow her name" do
    owner = @agent.user
    owner.update_columns(username: nil)
    with_setting(:app, :sign_up_card, true) do
      assert SignUp.for?(owner.reload), "the card is owed"

      email = receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Lunch",
        body: "Tuesday?", message_id: "before-card@example.com")

      assert_not email.bounced?, "it named an agent"
      assert_empty @submissions
      assert_not @agent.reload.mailed?

      # An ordinary workspace: the bare address it had still reaches it once she has a username.
      owner.update_columns(username: "maya")
      receive_inbound_email_from_mail(from: "maya@example.com", to: "travel@agents.example", subject: "Lunch",
        body: "Tuesday?", message_id: "after-card@example.com")
      assert_equal "email:#{@agent.id}:after-card@example.com", @submissions.sole["requestId"], "once signed, as before"
    end
  end
end
