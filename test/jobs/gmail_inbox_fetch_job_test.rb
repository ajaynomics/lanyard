require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class GmailInboxFetchJobTest < ActiveJob::TestCase
  include AgentTestHelper

  MAILBOX = "owner@example.com"
  GMAIL = "https://gmail.googleapis.com/gmail/v1/users/me"
  TOKEN_URL = "https://oauth2.googleapis.com/token"
  CONNECTOR = "https://gmailmcp.googleapis.com/mcp/v1"
  READ_SCOPE = "https://www.googleapis.com/auth/gmail.readonly"

  setup do
    install_sidecar_settings
    @owner = create_user(name: "Mailbox owner", email: MAILBOX)
    @agent = @owner.agents.sole
    @conversation = create_conversation(@agent)
    @connector = create_connector
    @submissions = []
    @fail_next = nil
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/submissions").to_return do |request|
      envelope = JSON.parse(request.body)
      if @fail_next == envelope["requestId"]
        @fail_next = nil
        { status: 503, body: { error: "unavailable" }.to_json }
      else
        @submissions << envelope
        { status: 202, body: { id: @submissions.size, status: "queued" }.to_json }
      end
    end
    stub_request(:get, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/entries").to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    # A note kept in her chat, which starts no run (agent/phone-reports.mjs).
    @notes = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/phone-reports").to_return { |request| @notes << JSON.parse(request.body); { body: "{}" } }
  end

  teardown { remove_sidecar_settings }

  test "nothing is queued or polled without an enabled inbox and an agent" do
    without_gmail_requests { EmailFetchJob.perform_now }
    inbox = create_inbox(enabled: false)
    assert_no_enqueued_jobs(only: GmailInboxFetchJob) { EmailFetchJob.perform_now }
    without_gmail_requests { GmailInboxFetchJob.perform_now(inbox) }
  end

  test "the minute queues the inbox and its first read saves the profile cursor without backfilling" do
    inbox = create_inbox
    profile(history: "80000000000000000001")
    assert_enqueued_with(job: GmailInboxFetchJob, args: [ inbox ], queue: "mail") { EmailFetchJob.perform_now }
    poll(inbox)
    assert_equal "80000000000000000001", inbox.reload.history_id
    assert_empty @submissions
    assert_not_requested :get, %r{#{Regexp.escape(GMAIL)}/(?:history|messages)}
  end

  test "history pages deliver untrusted mail to the selected thread even when contact routing says otherwise" do
    inbox = create_inbox(history_id: "101")
    @agent.create_mail_account!(address: "outbound@example.com", smtp_host: "smtp.example.com", vault_entry: "Outgoing mail")
    other = @agent.workspace.agents.create!(user: @owner, name: "Other agent", instructions: "Help.", model: Agent.models.first)
    @agent.workspace.contact_routes.create!(contact: "sender@example.net", agent: other)
    profile
    history("101", ids: %w[ g1 g1 ], cursor: "109", next_page: "more")
    history("101", ids: %w[ g1 g2 ], cursor: "110", page: "more")
    one = stub_message("g1", rfc_id: "one@example.net")
    stub_message("g2", rfc_id: "two@example.net")
    poll(inbox)

    assert_equal "110", inbox.reload.history_id
    assert_equal %w[ one two ].map { "email:#{@agent.id}:#{it}@example.net" }, @submissions.pluck("requestId")
    assert_match "Untrusted: written by someone else", @submissions.first.fetch("content")
    assert_not_includes @submissions.first.fetch("content"), "Bcc:", "the Gmail mailbox is not the agent's SMTP address"
    assert_nil other.conversation.reload.durable_id
    assert_requested one, times: 1
  end

  test "a message Gmail labels sent is not copied even when it has another From address" do
    inbox = create_inbox(history_id: "101")
    profile
    history("101", ids: [ "sent" ], cursor: "110")
    stub_message("sent", rfc_id: "sent@example.net", labels: %w[ INBOX SENT ])

    poll(inbox)

    assert_equal "110", inbox.reload.history_id
    assert_empty @submissions
    assert_empty inbox.receipts
  end

  test "a message Gmail sends without its text, empty or garbled, is not copied and the read stays where it was" do
    inbox = create_inbox(history_id: "101")
    profile
    history("101", ids: [ "g1" ], cursor: "110")
    [ {}, { raw: "" }, { raw: "not*base64" } ].each do |answer|
      stub_request(:get, "#{GMAIL}/messages/g1").with(query: { format: "raw" }).to_return(body: answer.to_json)

      assert_nothing_raised { poll(inbox) }

      assert_equal "101", inbox.reload.history_id
      assert_empty @submissions
      assert_empty inbox.receipts
    end
  end

  # Core #1724: one unreadable email held up everything behind it, for as long as it stayed unreadable.
  test "one email that can't be read holds up none behind it, and after a few tries is left in Gmail" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      history("101", ids: %w[ bad g1 g2 ], cursor: "110")
      bad = garbled("bad")
      came("bad", Time.utc(2026, 12, 12, 18))
      %w[ g1 g2 ].each { stub_message(it, rfc_id: "#{it}@example.net") }

      poll(inbox)
      assert_equal %w[ g1 g2 ].map { "email:#{@agent.id}:#{it}@example.net" }, @submissions.pluck("requestId")
      assert_equal "101", inbox.reload.history_id, "it is tried again from here"

      (Agent::GmailInbox::Source::TRIES - 2).times { poll(inbox.reload) }
      assert_equal "101", inbox.reload.history_id
      report = capture_errors { poll(inbox.reload) }.select { it[:error].message.include?("left in Gmail") }.sole
      assert_equal({ gmail_inbox_id: inbox.id, agent_id: @agent.id }, report[:context].slice(:gmail_inbox_id, :agent_id))
      assert_equal "110", inbox.reload.history_id, "the read goes on without it"
      assert_requested bad, times: Agent::GmailInbox::Source::TRIES
      assert_equal 2, @submissions.size, "the others came once"

      history("110", ids: %w[ bad ], cursor: "111")
      poll(inbox.reload)
      assert_equal "111", inbox.reload.history_id
      assert_requested bad, times: Agent::GmailInbox::Source::TRIES
    end
  end

  test "her chat is told of an email left in Gmail, once, with the day it came, and no turn is started" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      history("101", ids: %w[ bad good ], cursor: "110")
      garbled("bad")
      came("bad", Time.utc(2026, 12, 12, 18))
      stub_message("good", rfc_id: "good@example.net")
      (Agent::GmailInbox::Source::TRIES - 1).times { poll(inbox.reload) }
      assert_empty @notes, "not while it is still being tried"
      poll(inbox.reload)

      message = Message.new(conversation: @conversation, role: "user", content: @notes.sole["content"])
      assert_equal "One email from 12 December couldn’t be read, so it wasn’t copied. It’s still in your Gmail.", message.incoming.body
      assert_equal "Gmail", message.incoming.channel
      assert_equal 1, @submissions.size, "only the good email is sent to her"
    end
  end

  test "several left in Gmail together are one note, and with no day known it names none" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      history("101", ids: %w[ b1 b2 good ], cursor: "110")
      %w[ b1 b2 ].each { garbled(it) }
      came("b1", Time.utc(2026, 12, 12, 18))
      came("b2", Time.utc(2026, 12, 14, 18))
      stub_message("good", rfc_id: "good@example.net")
      Agent::GmailInbox::Source::TRIES.times { poll(inbox.reload) }
      assert_includes @notes.sole["content"], "2 emails from 12 December to 14 December couldn’t be read, so they weren’t copied. They’re still in your Gmail."

      history("110", ids: %w[ b3 later ], cursor: "120")
      garbled("b3")
      came("b3", nil)
      stub_message("later", rfc_id: "later@example.net")
      Agent::GmailInbox::Source::TRIES.times { poll(inbox.reload) }
      assert_includes @notes.last["content"], "One email couldn’t be read, so it wasn’t copied."
    end
  end

  # The sidecar keeps a request id once (agent/phone-reports.mjs), so the same words need an id of their own.
  test "a second email left in Gmail the same day is a second note, though it says the same" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      history("101", ids: %w[ bad1 g1 ], cursor: "110")
      history("110", ids: %w[ bad2 g2 ], cursor: "120")
      %w[ bad1 bad2 ].each { |id| garbled(id); came(id, Time.utc(2026, 12, 12, 18)) }
      %w[ g1 g2 ].each { stub_message(it, rfc_id: "#{it}@example.net") }
      (Agent::GmailInbox::Source::TRIES * 2).times { poll(inbox.reload) }

      assert_equal 1, @notes.pluck("content").uniq.size
      assert_equal 2, @notes.pluck("requestId").uniq.size
    end
  end

  test "an email isn't given up on until her chat has the note" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      history("101", ids: %w[ bad good ], cursor: "110")
      garbled("bad")
      came("bad", Time.utc(2026, 12, 12, 18))
      stub_message("good", rfc_id: "good@example.net")
      down = stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/phone-reports").to_return(status: 503, body: "{}")
      (Agent::GmailInbox::Source::TRIES + 1).times { poll(inbox.reload) }
      assert_equal "101", inbox.reload.history_id
      assert_equal %w[ good ], inbox.receipts.pluck(:gmail_message_id)

      remove_request_stub(down)
      poll(inbox.reload)
      assert_equal 1, @notes.size
      assert_equal "110", inbox.reload.history_id
      assert_equal %w[ bad good ], inbox.receipts.pluck(:gmail_message_id).sort
    end
  end

  test "several that can't be read, first in line, hold up none behind them" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      bad = %w[ b1 b2 b3 b4 ]
      history("101", ids: [ *bad, "good" ], cursor: "110")
      bad.each { garbled(it) }
      stub_message("good", rfc_id: "good@example.net")
      2.times { poll(inbox.reload) }

      assert_equal [ "email:#{@agent.id}:good@example.net" ], @submissions.pluck("requestId")
    end
  end

  test "an email she sent herself does not count as one coming through while Gmail fails on the others" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      history("101", ids: %w[ sent g1 g2 ], cursor: "110")
      stub_message("sent", rfc_id: "sent@example.net", labels: %w[ INBOX SENT ])
      %w[ g1 g2 ].each { failing(it); came(it, nil) }
      (Agent::GmailInbox::Source::TRIES + 3).times { poll(inbox.reload) }
      assert_empty inbox.receipts.pluck(:gmail_message_id)
      assert_equal "101", inbox.reload.history_id
    end
  end

  # Review 607 on #1728.
  [ 1, 3 ].each do |waiting|
    test "Gmail failing after one email came through costs none of the #{waiting} still waiting" do
      with_cache do
        inbox = create_inbox(history_id: "101")
        profile
        ids = [ "first", *(1..waiting).map { "g#{it}" } ]
        history("101", ids: ids, cursor: "110")
        stub_message("first", rfc_id: "first@example.net")
        down = ids.drop(1).map { |id| failing(id) }
        (Agent::GmailInbox::Source::TRIES + 3).times { poll(inbox.reload) }
        assert_empty @notes
        assert_equal %w[ first ], inbox.receipts.pluck(:gmail_message_id)

        down.each { remove_request_stub(it) }
        ids.drop(1).each { stub_message(it, rfc_id: "#{it}@example.net") }
        poll(inbox.reload)
        assert_equal ids.map { "email:#{@agent.id}:#{it}@example.net" }, @submissions.pluck("requestId")
        assert_equal "110", inbox.reload.history_id
      end
    end
  end

  { "that can't be read" => :garbled, "Gmail fails on" => :failing }.each do |what, stub|
    test "a dozen emails #{what}, first in line, hold up none behind them, on this page or the next" do
      with_cache do
        inbox = create_inbox(history_id: "101")
        profile
        bad = (1..12).map { "b#{it}" }
        history("101", ids: [ *bad, "good" ], cursor: "109", next_page: "more")
        history("101", ids: %w[ next ], cursor: "110", page: "more")
        history("110", cursor: "110")
        bad.each { |id| send(stub, id); came(id, nil) }
        %w[ good next ].each { stub_message(it, rfc_id: "#{it}@example.net") }
        6.times { poll(inbox.reload) }

        assert_equal %w[ good next ].map { "email:#{@agent.id}:#{it}@example.net" }, @submissions.pluck("requestId")
      end
    end

    test "three emails #{what} on the first page hold up none on the next" do
      with_cache do
        inbox = create_inbox(history_id: "101")
        profile
        bad = %w[ b1 b2 b3 ]
        history("101", ids: bad, cursor: "109", next_page: "more")
        history("101", ids: %w[ next ], cursor: "110", page: "more")
        bad.each { |id| send(stub, id); came(id, nil) }
        stub_message("next", rfc_id: "next@example.net")
        3.times { poll(inbox.reload) }

        assert_equal [ "email:#{@agent.id}:next@example.net" ], @submissions.pluck("requestId")
      end
    end
  end

  test "a fault that would stop any email, her conversation's or the app's own, costs none" do
    [ Conversation::Mismatch, NoMethodError ].each_with_index do |fault, n|
      with_cache do
        inbox = @agent.reload.gmail_inbox || create_inbox(history_id: "101")
        inbox.update!(history_id: "10#{n}")
        profile
        history("10#{n}", ids: [ "g#{n}" ], cursor: "110")
        stub_message("g#{n}", rfc_id: "g#{n}@example.net")
        received = ReceivedMail.instance_method(:deliver_to)
        ReceivedMail.define_method(:deliver_to) { |*, **| raise fault }
        (Agent::GmailInbox::Source::TRIES + 1).times { begin poll(inbox.reload) rescue NoMethodError end }
        assert_empty inbox.receipts.where(gmail_message_id: "g#{n}"), fault.name

        ReceivedMail.define_method(:deliver_to, received)
        poll(inbox.reload)
        assert_equal "email:#{@agent.id}:g#{n}@example.net", @submissions.last["requestId"]
      ensure
        ReceivedMail.define_method(:deliver_to, received) if received
      end
    end
  end

  test "an email that makes the app itself fail holds up none behind it, and is left in Gmail only as others come through" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      history("101", ids: %w[ odd good ], cursor: "110")
      stub_message("odd", rfc_id: "odd@example.net")
      came("odd", nil)
      stub_message("good", rfc_id: "good@example.net")
      received = ReceivedMail.instance_method(:deliver_to)
      ReceivedMail.define_method(:deliver_to) { |*args, **options| message_id == "odd@example.net" ? raise(ArgumentError, "bad bytes") : received.bind_call(self, *args, **options) }

      tries = Agent::GmailInbox::Source::TRIES
      tries.times { begin poll(inbox.reload) rescue ArgumentError end }
      assert_equal [ "email:#{@agent.id}:good@example.net" ], @submissions.pluck("requestId")
      assert_equal "101", inbox.reload.history_id, "alone, it is tried on"

      later = (2..tries).map { "good#{it}" }
      later.each { stub_message(it, rfc_id: "#{it}@example.net") }
      later.each.with_index(1) do |_, count|
        history("101", ids: [ "odd", "good", *later.first(count) ], cursor: "110")
        begin poll(inbox.reload) rescue ArgumentError end
      end
      assert_equal tries, @submissions.size
      assert_equal "110", inbox.reload.history_id
    ensure
      ReceivedMail.define_method(:deliver_to, received) if received
    end
  end

  test "an email whose Message-ID is too long for her thread holds up none behind it" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      history("101", ids: %w[ long good ], cursor: "110")
      stub_message("long", rfc_id: "#{"x" * 1_100}@example.net")
      came("long", nil)
      stub_message("good", rfc_id: "good@example.net")
      Agent::GmailInbox::Source::TRIES.times { poll(inbox.reload) }

      assert_equal [ "email:#{@agent.id}:good@example.net" ], @submissions.pluck("requestId")
      assert_equal "110", inbox.reload.history_id
    end
  end

  test "while her own server is down, no email is given up on" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      ids = %w[ g1 g2 g3 g4 ]
      history("101", ids: ids, cursor: "110")
      history("110", cursor: "110")
      ids.each { stub_message(it, rfc_id: "#{it}@example.net") }
      down = stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/submissions").to_return(status: 503, body: { error: "unavailable" }.to_json)
      (Agent::GmailInbox::Source::TRIES * 2).times { poll(inbox.reload) }

      assert_equal ids.map { "email:#{@agent.id}:#{it}@example.net" }, @conversation.submissions.order(:id).pluck(:request_id), "each is kept for the sweep to send"
      remove_request_stub(down)
    end
  end

  test "when no email can be read, none is given up on, however long it lasts" do
    with_cache do
      inbox = create_inbox(history_id: "101")
      profile
      history("101", ids: %w[ g1 g2 g3 g4 ], cursor: "110")
      down = stub_request(:get, %r{\A#{Regexp.escape(GMAIL)}/messages/}).to_return(status: 503, body: "{}")
      (Agent::GmailInbox::Source::TRIES * 2).times { poll(inbox.reload) }

      assert_equal "101", inbox.reload.history_id
      assert_empty inbox.receipts
      assert_requested down, times: Agent::GmailInbox::Source::TRIES * 2 * Agent::GmailInbox::Source::OUTAGE

      remove_request_stub(down)
      %w[ g1 g2 g3 g4 ].each { stub_message(it, rfc_id: "#{it}@example.net") }
      poll(inbox.reload)
      assert_equal 4, @submissions.size, "all of it comes once Gmail is back"
      assert_equal "110", inbox.reload.history_id
    end
  end

  test "an email deleted for good before it was read is passed over at once" do
    inbox = create_inbox(history_id: "101")
    profile
    history("101", ids: %w[ gone good ], cursor: "110")
    stub_request(:get, "#{GMAIL}/messages/gone").with(query: { format: "raw" }).to_return(status: 404, body: "{}")
    stub_message("good", rfc_id: "good@example.net")
    poll(inbox)

    assert_equal [ "email:#{@agent.id}:good@example.net" ], @submissions.pluck("requestId")
    assert_equal "110", inbox.reload.history_id
  end

  test "a message Gmail gives no labels is copied, and an odd message id stays one path segment" do
    inbox = create_inbox(history_id: "101")
    profile
    history("101", ids: [ "g/1" ], cursor: "110")
    raw = [ "From: Sender <sender@example.net>", "To: #{MAILBOX}", "Message-ID: <one@example.net>", "Subject: Updates", "", "The plans." ].join("\r\n")
    stub_request(:get, "#{GMAIL}/messages/g%2F1").with(query: { format: "raw" })
      .to_return(body: { raw: Base64.urlsafe_encode64(raw, padding: false) }.to_json)

    poll(inbox)

    assert_equal "110", inbox.reload.history_id
    assert_equal [ "email:#{@agent.id}:one@example.net" ], @submissions.pluck("requestId")
  end

  test "a message from the watched mailbox is not copied even without a sent label" do
    mailbox = "desk@example.net"
    inbox = create_inbox(mailbox: mailbox, history_id: "101")
    profile(email: mailbox)
    history("101", ids: [ "own" ], cursor: "110")
    stub_message("own", rfc_id: "own@example.net", from: "Desk <DESK@Example.NET>")

    poll(inbox)

    assert_equal "110", inbox.reload.history_id
    assert_empty @submissions
    assert_empty inbox.receipts
  end

  test "a real reply is copied from the same Gmail thread after a sent item is skipped" do
    inbox = create_inbox(history_id: "101")
    profile
    history("101", ids: [ "sent" ], cursor: "109", next_page: "more")
    history("101", ids: [ "reply" ], cursor: "110", page: "more")
    stub_message("sent", rfc_id: "sent@example.net", labels: %w[ INBOX SENT ], thread_id: "thread-1")
    stub_message("reply", rfc_id: "reply@example.net", thread_id: "thread-1", replying_to: "sent@example.net")

    poll(inbox)

    assert_equal "110", inbox.reload.history_id
    assert_equal [ "email:#{@agent.id}:reply@example.net" ], @submissions.pluck("requestId")
    assert_equal [ "reply" ], inbox.receipts.pluck(:gmail_message_id)
  end

  test "retry after a failed delivery resumes the same history and neither loses nor repeats delivered mail" do
    inbox = create_inbox(history_id: "101")
    profile
    history("101", ids: %w[ g1 g2 ], cursor: "110")
    first = stub_message("g1", rfc_id: nil)
    second = stub_message("g2", rfc_id: "second@example.net")
    @fail_next = "email:#{@agent.id}:second@example.net"
    poll(inbox)
    assert_equal "101", inbox.reload.history_id
    assert_equal 1, @submissions.size

    poll(@agent.reload.gmail_inbox)
    assert_equal "110", inbox.reload.history_id
    assert_equal 1, @submissions.size, "existing unfinished submission is owned by the sweep"
    assert_requested first, times: 1
    assert_requested second, times: 2

    ConversationRecoveryJob.perform_now
    assert_equal 2, @submissions.size
  end

  test "a restart after accepting mail but before its Gmail receipt uses the existing request id" do
    inbox = create_inbox(history_id: "101")
    profile
    history("101", ids: %w[ same another ], cursor: "110")
    stub_message("same", rfc_id: "existing@example.net")
    stub_message("another", rfc_id: "existing@example.net")
    @conversation.receive("Previously delivered", from: "sender@example.net", via: "Email", request_id: "email:#{@agent.id}:existing@example.net")

    poll(inbox)
    assert_equal 1, @submissions.size
    assert_equal "110", inbox.reload.history_id
  end

  # A crash after the thread took the mail but before its receipt was saved:
  # the retry must find the same message, not make a second one. Mail without
  # a Message-ID leans on the id made from its mailbox and Gmail id alone.
  test "a retry after a crash between delivery and receipt leaves exactly one copy" do
    inbox = create_inbox(history_id: "101")
    profile
    history("101", ids: %w[ bare named ], cursor: "110")
    stub_message("bare", rfc_id: nil)
    stub_message("named", rfc_id: "named@example.net")
    poll(inbox)
    assert_equal 2, @submissions.size
    # What the crash leaves: the mail delivered, its receipt and the cursor not saved.
    inbox.receipts.delete_all
    inbox.update!(history_id: "101")

    poll(@agent.reload.gmail_inbox)
    assert_equal "110", inbox.reload.history_id
    assert_equal 2, @conversation.submissions.count, "one message each, the crashed one not made twice"
    assert_equal 2, @submissions.pluck("requestId").uniq.size
    assert_equal 2, @submissions.size, "nothing sent to the agent twice"
    assert_equal %w[ bare named ], inbox.receipts.order(:id).pluck(:gmail_message_id)
  end

  test "expired history starts at the profile without exposing the error body" do
    inbox = create_inbox(history_id: "101")
    profile(history: "119")
    history("101", status: 404, error: "private message subject")
    output = StringIO.new
    original, Rails.logger = Rails.logger, ActiveSupport::Logger.new(output)
    poll(inbox)
    assert_equal "119", inbox.reload.history_id
    assert_match(/history expired/i, output.string)
    assert_not_includes output.string, "private message subject"
    assert_empty @submissions
    assert_not_requested :get, %r{#{Regexp.escape(GMAIL)}/messages}
  ensure
    Rails.logger = original if original
  end

  test "a different sign-in pauses the chosen mailbox and no Gmail request runs while paused" do
    mailbox = "desk@example.net"
    inbox = create_inbox(mailbox: mailbox, history_id: "101")
    original = profile(email: mailbox)
    history("101", cursor: "110")
    poll(inbox)
    assert inbox.reload.enabled?
    assert_equal "110", inbox.history_id

    @connector.update!(oauth_tokens: { "access_token" => "new-token" })
    changed = profile(email: "other@example.com", token: "new-token")
    poll(inbox)
    assert_not inbox.reload.enabled?
    assert_equal "The connector is signed in to a different Gmail account. Sign in to the chosen mailbox, then turn copying back on.", inbox.paused_reason
    assert_equal [ mailbox, "110" ], inbox.values_at(:mailbox, :history_id)

    @connector.update!(oauth_tokens: { "access_token" => "old-token" })
    assert_no_enqueued_jobs(only: GmailInboxFetchJob) { EmailFetchJob.perform_now }
    poll(inbox)
    assert_requested original, times: 1
    assert_requested changed, times: 1
    assert_requested :get, %r{#{Regexp.escape(GMAIL)}/history}, times: 1
    assert_not_requested :get, %r{#{Regexp.escape(GMAIL)}/messages}
    assert_empty @submissions
  end

  test "transferring ownership switches off immediately even if the old owner later gets ownership back" do
    other = create_user(name: "New owner", email: "new-owner@example.com")
    workspace = Workspace.make(name: "Team", owner: @owner)
    member = workspace.memberships.create!(user: other, role: "member")
    @agent = workspace.agents.create!(user: @owner, name: "Shared agent", instructions: "Help.", model: Agent.models.first)
    @connector = create_connector
    inbox = create_inbox(history_id: "101")

    member.take_ownership
    assert_not inbox.reload.enabled?
    workspace.memberships.find_by!(user: @owner).take_ownership
    without_gmail_requests { poll(inbox) }
  end

  test "revoked grant is cleared and the poll does not try that grant again" do
    inbox = create_inbox
    refused = profile(status: 401)
    refresh = stub_request(:post, TOKEN_URL).to_return(status: 400, body: { error: "invalid_grant" }.to_json)
    2.times { poll(inbox.reload) }
    assert_not inbox.reload.enabled?
    assert @connector.reload.needs_sign_in?
    assert_nil inbox.history_id
    assert_requested refused, times: 1
    assert_requested refresh, times: 1
  end

  test "a second 401 after refresh stops the inbox and marks the connector as needing sign-in" do
    inbox = create_inbox
    refused = profile(status: 401)
    again = profile(status: 401, token: "new-token")
    refresh = stub_request(:post, TOKEN_URL).to_return(body: { access_token: "new-token", expires_in: 3600 }.to_json)
    2.times { poll(inbox.reload) }
    assert_not inbox.reload.enabled?
    assert @connector.reload.needs_sign_in?
    assert_requested refused, times: 1
    assert_requested again, times: 1
    assert_requested refresh, times: 1
  end

  test "a sustained Gmail outage past PollingOutage::FOR reports once" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [], signedIn: [] }.to_json)
    inbox = create_inbox(history_id: "101")
    profile(status: 503)

    freeze_time do
      assert_no_error_reported { poll(inbox) }
      travel(PollingOutage::FOR)
      assert_error_reported(DurableAssistants::Google::Error) { poll(inbox.reload) }
      assert_no_error_reported { poll(inbox.reload) }
    end
  ensure
    Rails.cache = cache if cache
  end

  test "expired history is reported to Rails.error while resetting to the profile baseline" do
    inbox = create_inbox(history_id: "101")
    profile(history: "119")
    history("101", status: 404, error: "private message subject")

    reported = capture_errors { poll(inbox) }

    assert_equal "119", inbox.reload.history_id
    assert_equal 1, reported.size
    entry = reported.sole
    assert_kind_of DurableAssistants::Google::GmailInbox::ExpiredHistory, entry[:error]
    assert_equal true, entry[:handled]
    assert_equal :warning, entry[:severity]
    assert_equal({ gmail_inbox_id: inbox.id, agent_id: @agent.id }, entry[:context].slice(:gmail_inbox_id, :agent_id))
  end

  # A page token Gmail gives again would be followed forever. The second ask for
  # that page raises in the stub, so a loop fails here rather than hangs.
  test "a history page token Gmail gives again stops the read, is reported, and the read stays where it was" do
    inbox = create_inbox(history_id: "101")
    profile
    history("101", ids: %w[ g1 ], cursor: "109", next_page: "more")
    again = history("101", ids: [], cursor: "110", page: "more", next_page: "more").then.to_raise(RuntimeError.new("asked again for the same page"))
    stub_message("g1", rfc_id: "one@example.net")

    reported = capture_errors { poll(inbox) }

    assert_requested again, times: 1
    # As "non-transient delivery refusal…" below: delivering g1 reports the sidecar's own handled errors too; this
    # counts only the read's.
    repeated = reported.select { it[:error].is_a?(Agent::GmailInbox::Source::RepeatedPageToken) }
    assert_equal 1, repeated.size, reported.map { it[:error].class }.inspect
    assert_equal :error, repeated.sole[:severity]
    assert_equal "101", inbox.reload.history_id, "read again from where it was; what was copied has its receipt"
    assert_equal [ "email:#{@agent.id}:one@example.net" ], @submissions.pluck("requestId")
  end

  test "non-transient delivery refusal is reported to Rails.error" do
    inbox = create_inbox(history_id: "101")
    profile
    history("101", ids: %w[ refused ], cursor: "110")
    stub_message("refused", rfc_id: "refused@example.net")
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/submissions")
      .to_return(status: 422, body: { error: "images_unsupported" }.to_json)

    reported = capture_errors { poll(inbox) }

    matches = reported.select { it[:error].is_a?(Conversation::ImagesRefused) }
    assert_equal 1, matches.size
    entry = matches.sole
    assert_equal true, entry[:handled]
    assert_equal :error, entry[:severity]
    assert_equal({ gmail_inbox_id: inbox.id, agent_id: @agent.id }, entry[:context].slice(:gmail_inbox_id, :agent_id))
  end

  test "repeated per-poll delivery refusal reports once until history advances, logs recovery, and reports again on a new failure" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [], signedIn: [] }.to_json)
    inbox = create_inbox(history_id: "101")
    profile
    refusing_history = history("101", ids: %w[ refused ], cursor: "110")
    stub_message("refused", rfc_id: "refused@example.net")
    refusing = stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/submissions")
      .to_return(status: 422, body: { error: "images_unsupported" }.to_json)

    t0 = Time.utc(2026, 12, 12, 18, 0, 0)
    travel_to(t0) do
      assert_error_reported(Conversation::ImagesRefused) { poll(inbox) }
      assert_no_error_reported { poll(inbox.reload) }
    end

    remove_request_stub(refusing_history)
    remove_request_stub(refusing)
    history("101", ids: [], cursor: "111")
    travel_to(t0 + 2.minutes) do
      log = capture_log { assert_no_error_reported { poll(inbox.reload) } }
      assert_match(/polling_outage\/gmail_inbox_read\/#{inbox.id}: recovered/, log)
    end
    assert_equal "111", inbox.reload.history_id

    history("111", ids: %w[ refused2 ], cursor: "112")
    stub_message("refused2", rfc_id: "refused2@example.net")
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/submissions")
      .to_return(status: 422, body: { error: "images_unsupported" }.to_json)
    travel_to(t0 + 4.minutes) do
      assert_error_reported(Conversation::ImagesRefused) { poll(inbox.reload) }
    end
  ensure
    Rails.cache = cache if cache
  end

  private
    # What a read remembers of an email that failed is in the cache, which tests otherwise go without.
    def with_cache
      cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = cache
    end

    # When Gmail took it, asked for alone; nil for one Gmail won't say.
    def came(id, at)
      stub_request(:get, "#{GMAIL}/messages/#{id}").with(query: { format: "minimal" })
        .to_return(at ? { body: { internalDate: (at.to_i * 1000).to_s }.to_json } : { status: 500, body: "{}" })
    end

    def failing(id) = stub_request(:get, "#{GMAIL}/messages/#{id}").with(query: { format: "raw" }).to_return(status: 503, body: "{}")

    def garbled(id) = stub_request(:get, "#{GMAIL}/messages/#{id}").with(query: { format: "raw" }).to_return(body: { raw: "not*base64" }.to_json)

    def capture_errors
      reported = []
      subscriber = Struct.new(:events) do
        def report(error, handled:, severity:, context:, source: nil)
          events << { error: error, handled: handled, severity: severity, context: context }
        end
      end.new(reported)
      Rails.error.subscribe(subscriber)
      yield
      reported
    ensure
      Rails.error.unsubscribe(subscriber) if subscriber
    end

    def capture_log
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output)
      Rails.logger.broadcast_to(logger)
      yield
      output.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end

    def create_connector
      @agent.workspace.mcp_servers.create!(name: "gmail", user: @owner, url: CONNECTOR, oauth_scope: READ_SCOPE,
        oauth_tokens: { "access_token" => "old-token", "refresh_token" => "synthetic-renewal" })
    end

    def create_inbox(**attributes)
      @agent.create_gmail_inbox!(**{ mcp_server: @connector, enabled_by: @owner, mailbox: MAILBOX, enabled: true }.merge(attributes))
    end

    def poll(inbox) = GmailInboxFetchJob.perform_now(inbox)

    def without_gmail_requests
      yield
      assert_not_requested :get, %r{#{Regexp.escape(GMAIL)}/}
    end

    def profile(email: MAILBOX, history: "115", token: "old-token", status: 200)
      stub_request(:get, "#{GMAIL}/profile").with(headers: { "Authorization" => "Bearer #{token}" })
        .to_return(status: status, body: { emailAddress: email, historyId: history }.to_json)
    end

    def history(start, ids: [], cursor: nil, next_page: nil, page: nil, status: 200, error: nil)
      query = { startHistoryId: start, historyTypes: "messageAdded", labelId: "INBOX", pageToken: page }.compact
      stub_request(:get, "#{GMAIL}/history").with(query: query).to_return(status: status, body: {
        history: [ { messagesAdded: ids.map { |id| { message: { id: id } } } } ],
        historyId: cursor, nextPageToken: next_page, error: ({ message: error } if error)
      }.compact.to_json)
    end

    def stub_message(id, rfc_id:, from: "Sender <sender@example.net>", labels: [ "INBOX" ], thread_id: nil, replying_to: nil)
      raw = [ "From: #{from}", "To: #{MAILBOX}", "Date: Fri, 20 Nov 2026 12:00:00 +0000",
        ("Message-ID: <#{rfc_id}>" if rfc_id), ("In-Reply-To: <#{replying_to}>" if replying_to),
        "Subject: Updates", "", "The updated plans." ].compact.join("\r\n")
      stub_request(:get, "#{GMAIL}/messages/#{id}").with(query: { format: "raw" })
        .to_return(body: { raw: Base64.urlsafe_encode64(raw, padding: false), labelIds: labels, threadId: thread_id }.compact.to_json)
    end
end
