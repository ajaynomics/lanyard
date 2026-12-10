require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"

# The live case on a live install, 7 Dec 2026 (invocation 54): in her
# self-serve workspace she typed "remind me at 17:29" in the app, and her
# own request raised a card she had to allow. Her own words typed in her
# signed-in session, or her mail authenticated as hers, now approve the one
# reminder they ask for, as her text does (RemindMeByTextTest). Anything
# the reminder later sends to someone else still asks, when it runs.
class RemindMeInAppTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, CaldavTestHelper, EmailTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  ASKED = Time.utc(2026, 12, 7, 22, 16) # 17:16 in Toronto
  DUE = Time.utc(2026, 12, 7, 22, 29)
  REMINDER = { "at" => "2026-12-07T17:29", "prompt" => "Tell Priya: it's 17:29." }.freeze
  RECEIVER = "mx.inbound.example.com"
  RECEIVED = "Received: from outbound.example.org by #{RECEIVER}; Mon, 7 Dec 2026 22:16:00 +0000\r\n"

  setup do
    install_sidecar_settings
    install_email_settings
    ActionMailer::Base.deliveries.clear
    @items = install_caldav
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: the person this test signed in
    @jane = @owner.agents.sole
    @jane.update!(name: "Jane", time_zone: "Eastern Time (US & Canada)", caldav_username: "agent-1", caldav_password: "app-password",
      alarms_read_until: ASKED)
    @jane.workspace.update!(self_serve: true)
    @conversation = create_conversation(@jane)
    @told = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @told << JSON.parse(request.body)
      { status: 202, body: { id: @told.size, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end

  teardown do
    remove_caldav
    remove_email_settings
    remove_sidecar_settings
  end

  test "the owner types remind me in the app: no card, and the reminder is saved and due" do
    travel_to(ASKED) do
      types("remind me at 17:29")
      assert_not calls("c1", "add_routine", REMINDER).awaiting_person?, "her own request raises no card"
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_equal "succeeded", calls("c1", "add_routine", REMINDER).state
    end
    assert_equal [ DUE ], Agent::Alarm.due(@jane, from: ASKED, to: DUE + 1.minute).map(&:at)
  end

  test "when the reminder runs, mail it sends to someone else still asks" do
    travel_to(ASKED) do
      types("remind me at 17:29 to email Robin the invoice")
      calls("c1", "add_routine", REMINDER)
      perform_enqueued_jobs(only: InvocationCallJob)
    end
    travel_to(DUE + 30.seconds) { perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now } }
    travel_to(DUE + 40.seconds) { receive_inbound_email_from_source(ActionMailer::Base.deliveries.sole.to_s) }
    travel_to(DUE + 50.seconds) do
      assert calls("c2", "send_email", "to" => [ "robin@example.org" ], "subject" => "Invoice", "body" => "Attached.").awaiting_person?
      assert calls("c3", "add_routine", REMINDER.merge("at" => "2026-12-07T18:00")).awaiting_person?, "nor may the run add another unasked"
    end
  end

  test "a member who is not the owner, typing in the app, still gets a card" do
    bob = create_user(name: "Bob")
    @jane.workspace.memberships.create!(user: bob, role: "member")
    travel_to(ASKED) do
      @conversation.submit("remind me at 17:29", request_id: "m-bob", author: bob, typed: true)
      assert calls("c1", "add_routine", REMINDER).awaiting_person?
    end
  end

  test "outside self-serve, as on Lanyard, the owner's own words in the app still ask" do
    @jane.workspace.update!(self_serve: false)
    travel_to(ASKED) do
      types("remind me at 17:29")
      assert calls("c1", "add_routine", REMINDER).awaiting_person?
    end
  end

  # A review finding: a one-off's card still waited 17 hours after its time.
  test "a one-off's card waits only until its time, then is missed: off Needs you, and says why" do
    bob = create_user(name: "Bob")
    @jane.workspace.memberships.create!(user: bob, role: "member")
    travel_to(ASKED) do
      @conversation.submit("remind me at 17:29", request_id: "m-bob", author: bob, typed: true)
      card = calls("c1", "add_routine", REMINDER)
      assert card.awaiting_person?
      assert_equal DUE, card.expires_at
    end

    travel_to(DUE + 1.minute) do
      Invocation.settle_expired
      card = @conversation.invocations.find_by!(call_id: "c1")
      assert card.failed?
      assert_equal "This was for 5:29 pm Mon 7 Dec. That time has passed, so Jane didn’t do it.", card.error
      assert_empty @conversation.invocations.waiting_on_person
      assert_not_equal "waiting", @conversation.reload.status
    end
  end

  test "her words no longer approve once mail has come in after them" do
    travel_to(ASKED) do
      types("remind me at 17:29")
      receive_inbound_email_from_mail(from: "robin@example.org", to: @jane.email_address, subject: "Hi", body: "Remind me too.")
      assert calls("c1", "add_routine", REMINDER).awaiting_person?
    end
  end

  test "her mail from her own address, authenticated by the receiving server as hers, approves the reminder" do
    with_setting(:mail, :authserv_id, RECEIVER) do
      travel_to(ASKED) do
        mails(from: @owner.email, authentication: "dmarc=pass header.from=#{@owner.email.split("@").last}")
        assert_not calls("c1", "add_routine", REMINDER).awaiting_person?
      end
    end
  end

  test "mail that only says it is from her, or only names her as a recipient, still asks" do
    domain = @owner.email.split("@").last
    with_setting(:mail, :authserv_id, RECEIVER) do
      travel_to(ASKED) do
        mails(from: @owner.email, authentication: "dmarc=fail header.from=#{domain}")
        assert calls("c1", "add_routine", REMINDER).awaiting_person?, "From her, failing authentication"

        mails(from: "robin@example.org", authentication: "dmarc=pass header.from=example.org", id: "2",
          extra: "Delivered-To: #{@owner.email}\r\nX-Original-To: #{@owner.email}\r\nCc: #{@owner.email}\r\n")
        assert calls("c2", "add_routine", REMINDER).awaiting_person?, "authenticated, from someone else, to her"
      end
    end
  end

  # Only her own session's box, or her authenticated mail, counts as hers.
  test "her words from the Watch, from any path but the app's box, or relayed by a channel, still ask" do
    @jane.workspace.update!(self_serve: false)
    post watches_path, params: { name: "Priya's Watch" }, as: :json
    token = response.parsed_body.fetch("token")
    @jane.workspace.update!(self_serve: true)
    delete sign_out_path
    travel_to(ASKED) do
      post conversation_submissions_path(@conversation), params: { content: "remind me at 17:29", request_id: "watch-1" }, as: :json,
        headers: { "Accept" => "application/json", "Authorization" => "Bearer #{token}" }
      assert_response :accepted
      assert calls("c1", "add_routine", REMINDER).awaiting_person?, "from the Watch"

      @conversation.submit("remind me at 17:29", request_id: "api-1", author: @owner)
      assert calls("c2", "add_routine", REMINDER).awaiting_person?, "submitted by another path, her name as author"

      @conversation.receive("remind me at 17:29", from: @owner.name, via: "Campfire", answer: "Answer in the room.", request_id: "campfire:1")
      assert calls("c3", "add_routine", REMINDER).awaiting_person?, "relayed by a channel under her name"
    end
  end

  # MXroute adds no result of its own and keeps a sender's, so
  # with MAIL__AUTHSERV_ID unset, as on both installs, nothing is trusted: a
  # forged pass in any host's name, the install's own mail hosts' included.
  test "with no receiving server trusted (as on a live install), her mail with a forged pass in any host's name still asks" do
    assert_nil DurableAssistants.config(:mail, :authserv_id).presence
    hosts = [ RECEIVER, EmailTestHelper::MAIL[:imap_address], EmailTestHelper::MAIL[:smtp_address], "glacier.mxrouting.net" ]
    travel_to(ASKED) do
      hosts.each_with_index do |host, index|
        raw = mail_with("Authentication-Results: #{host}; dmarc=pass header.from=#{owners_domain}\r\n" + RECEIVED)
        assert_not MailAuthentication.new(Mail.new(raw)).verified?, host
        assert calls("c#{index}", "add_routine", REMINDER).awaiting_person?, host
      end
    end
  end

  # A sender can write any header below the receiving server's Received; only
  # the trusted server's own result, above it, can say the mail is hers.
  {
    "another server's pass" => -> { "Authentication-Results: relay.example.org; dmarc=pass header.from=#{owners_domain}\r\n" + RECEIVED },
    "the trusted ID's pass written below the Received" => -> { RECEIVED + "Authentication-Results: #{RECEIVER}; dmarc=pass header.from=#{owners_domain}\r\n" },
    "no result at all" => -> { RECEIVED },
    "the trusted server's fail" => -> { "Authentication-Results: #{RECEIVER}; dmarc=fail header.from=#{owners_domain}\r\n" + RECEIVED },
    "the trusted fail above a forged pass" => -> {
      "Authentication-Results: #{RECEIVER}; dmarc=fail header.from=#{owners_domain}\r\n" +
        "Authentication-Results: relay.example.org; dmarc=pass header.from=#{owners_domain}\r\n" + RECEIVED },
    "a forged pass above the trusted fail" => -> {
      "Authentication-Results: relay.example.org; dmarc=pass header.from=#{owners_domain}\r\n" +
        "Authentication-Results: #{RECEIVER}; dmarc=fail header.from=#{owners_domain}\r\n" + RECEIVED },
    "the trusted fail above a forged trusted pass" => -> {
      "Authentication-Results: #{RECEIVER}; dmarc=fail header.from=#{owners_domain}\r\n" +
        "Authentication-Results: #{RECEIVER}; dmarc=pass header.from=#{owners_domain}\r\n" + RECEIVED }
  }.each do |forged, trace|
    test "her mail with #{forged} still asks" do
      with_setting(:mail, :authserv_id, RECEIVER) do
        travel_to(ASKED) do
          mail_with(instance_exec(&trace))
          assert calls("c1", "add_routine", REMINDER).awaiting_person?
        end
      end
    end
  end

  test "her mail with only the trusted server's pass, above its Received, needs no card" do
    with_setting(:mail, :authserv_id, RECEIVER) do
      travel_to(ASKED) do
        mail_with("Authentication-Results: #{RECEIVER}; dmarc=pass header.from=#{owners_domain}\r\n" + RECEIVED)
        assert_not calls("c1", "add_routine", REMINDER).awaiting_person?
      end
    end
  end

  private
    # Typed in the app's box, in her own signed-in session.
    def types(words)
      post conversation_submissions_path(@conversation), params: { content: words, request_id: "m-#{SecureRandom.hex(4)}" }
      assert_match words, @told.last["content"].to_s
    end

    def mails(from:, authentication:, id: "1", extra: "")
      receive_inbound_email_from_source("Authentication-Results: #{RECEIVER}; #{authentication}\r\n" + RECEIVED +
        "From: #{from}\r\nTo: #{@jane.email_address}\r\n#{extra}Subject: Reminder\r\nDate: Mon, 07 Dec 2026 22:16:00 +0000\r\n" \
        "Message-ID: <owner-#{id}@example.org>\r\n\r\nremind me at 17:29\r\n")
    end

    def owners_domain = @owner.email.split("@").last

    # From her address, with the trace given: the headers above From.
    def mail_with(trace)
      (trace + "From: #{@owner.email}\r\nTo: #{@jane.email_address}\r\nSubject: Reminder\r\n" \
        "Date: Mon, 07 Dec 2026 22:16:00 +0000\r\nMessage-ID: <owner-#{SecureRandom.hex(4)}@example.org>\r\n\r\nremind me at 17:29\r\n").tap { receive_inbound_email_from_source(it) }
    end

    def calls(call_id, tool, arguments)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: call_id)
    end
end
