require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/dkim_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# #261: an agent's calendar invitations reach its guests. Neither CalDAV
# server schedules, so the invitation goes as mail from the agent's own
# account (RFC 6047 iMIP): METHOD:REQUEST to add or change, METHOD:CANCEL to
# delete, and a guest's METHOD:REPLY sets their PARTSTAT on the stored event.
#
# The three REPLY fixtures are synthetic data shaped like Google Calendar's,
# Microsoft Exchange's and Apple Calendar's real output: Google's UTC times and
# X-NUM-GUESTS, Exchange's bare PRODID, Windows time zone and "Accepted:"
# summary, Apple's quoted CN, EMAIL= parameter and REQUEST-STATUS. No real
# mailbox, address or event was used.
#
# The CalDAV server, the vault command and the sidecar are stand-ins; the
# ledger, the mailer, Dispatch and the thread run for real.
class CalendarInvitesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include CaldavTestHelper
  include EmailTestHelper
  include PassboltTestHelper
  include ActiveJob::TestHelper
  include ActionMailbox::TestHelper
  include DkimTestHelper

  SMTP = "smtp.mail.example.com"
  DESK = "desk@mail.example.com"
  GUEST = "lee@example.net"
  RECEIVER = "mx.inbound.example.com"
  RECEIVED = "Received: from outbound.example.net by #{RECEIVER}; Thu, 19 Nov 2026 14:29:00 +0000\r\n"
  DKIM_PASS = "Authentication-Results: #{RECEIVER}; dkim=pass header.d=example.net\r\n"
  EVENT = { "list" => "calendar", "title" => "Site visit", "start" => "2026-11-24T15:00", "location" => "Main St" }.freeze

  setup do
    ActionMailer::Base.deliveries.clear
    install_sidecar_settings
    install_email_settings
    install_fake_passbolt(name: "Agent mailbox", uri: SMTP)
    @items = install_caldav(username: "agent-1", password: "app-password")
    @maya = create_user(name: "Maya")
    @agent = @maya.agents.sole
    @agent.update!(time_zone: "Eastern Time (US & Canada)", caldav_username: "agent-1", caldav_password: "app-password")
    @conversation = create_conversation(@agent)
    @account = @agent.create_mail_account!(address: DESK, display_name: "Maya's desk", smtp_host: SMTP, vault_entry: "Agent mailbox")

    @told = []
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions\z}).to_return { |request|
      @told << JSON.parse(request.body)
      { status: 202, body: { id: @told.size, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end

  teardown do
    restore_dns
    remove_caldav
    remove_fake_passbolt
    remove_email_settings
    remove_sidecar_settings
  end

  test "a guest is written as an attendee, the agent as the organiser, and the invitation is emailed as iMIP asks" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]

    stored = @items["calendar"][saved[:id]].last
    assert_match "ORGANIZER:mailto:#{DESK}", stored
    assert_match "ATTENDEE;RSVP=TRUE:mailto:#{GUEST}", stored

    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ GUEST ], mail.to
    assert_equal "Maya's desk <#{DESK}>", mail[:from].to_s
    assert_equal "Invitation: Site visit", mail.subject
    assert_match "Site visit", mail.text_part.decoded

    part = calendar_part(mail)
    assert_equal "REQUEST", part.content_type_parameters["method"], "RFC 6047 wants the method on the part"
    assert_equal "utf-8", part.content_type_parameters["charset"].downcase
    assert_match "METHOD:REQUEST", part.decoded
    assert_match "UID:#{saved[:id]}@durable-assistants", part.decoded
    assert_match "ORGANIZER:mailto:#{DESK}", part.decoded
    assert_match "ATTENDEE", part.decoded

    attached = mail.attachments.sole
    assert_equal "invite.ics", attached.filename
    assert_match "METHOD:REQUEST", attached.decoded
  end

  test "the card that allows the event says the guests get an invitation, and names them" do
    assert_equal "waiting", receive("c1", "calendar_save_event", EVENT.merge("invite" => [ GUEST ]))[:status]
    invocation = @conversation.invocations.find_by!(call_id: "c1")

    assert_equal "Add Site visit and email an invitation to #{GUEST}?", invocation.approval_title
    assert_match(/#{Regexp.escape(GUEST)} gets an emailed invitation from #{Regexp.escape(DESK)}/, invocation.approval_note)
    assert_empty ActionMailer::Base.deliveries
  end

  test "a change to an event with guests invites them again, one SEQUENCE on" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    ActionMailer::Base.deliveries.clear

    done = save("c2", { "list" => "calendar", "id" => saved[:id], "start" => "2026-11-24T16:00" })

    assert_equal [ GUEST ], done[:result][:invited][:sent]
    mail = ActionMailer::Base.deliveries.sole
    assert_equal "Updated invitation: Site visit", mail.subject
    assert_match "SEQUENCE:1", calendar_part(mail).decoded
    assert_match "METHOD:REQUEST", calendar_part(mail).decoded
  end

  test "deleting an event with guests cancels it with them" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    ActionMailer::Base.deliveries.clear

    done = delete_event("c2", saved[:id])

    assert_equal [ GUEST ], done[:result][:cancelled][:sent]
    assert_empty @items["calendar"]
    mail = ActionMailer::Base.deliveries.sole
    assert_equal "Cancelled: Site visit", mail.subject
    assert_equal "CANCEL", calendar_part(mail).content_type_parameters["method"]
    assert_match "METHOD:CANCEL", calendar_part(mail).decoded
    assert_match "STATUS:CANCELLED", calendar_part(mail).decoded
  end

  # The review of #194/#261: a call that will mail guests asks first, even
  # when it names nobody new. The approval that invited them was for that
  # invitation, not for whatever the agent writes next.
  test "a change that names nobody new still waits for the person, because it mails the guests already on the event" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    ActionMailer::Base.deliveries.clear
    change = { "list" => "calendar", "id" => saved[:id], "title" => "Anything the agent likes" }

    assert_equal "waiting", run_call("c2", "calendar_save_event", change)[:status]
    invocation = @conversation.invocations.find_by!(call_id: "c2")
    assert invocation.awaiting_person?, "a change that mails an outside guest waits"
    assert_equal [ GUEST ], invocation.recipients
    assert_equal "Change Anything the agent likes and email an invitation to #{GUEST}?", invocation.approval_title
    assert_empty ActionMailer::Base.deliveries, "nothing goes before the person allows it"

    invocation.approve!(by: @maya)
    run_call("c2", "calendar_save_event", change)
    assert_equal [ GUEST ], ActionMailer::Base.deliveries.sole.to
  end

  test "a delete that will cancel with an outside guest waits for the person" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    ActionMailer::Base.deliveries.clear

    assert_equal "waiting", run_call("c2", "calendar_delete", "list" => "calendar", "id" => saved[:id])[:status]
    invocation = @conversation.invocations.find_by!(call_id: "c2")
    assert invocation.awaiting_person?, "a delete that mails an outside guest waits"
    assert_equal [ GUEST ], invocation.recipients
    assert_equal "Delete “Site visit” and email a cancellation to #{GUEST}?", invocation.approval_title
    perform_enqueued_jobs(only: InvocationPreviewJob)
    assert_equal [ GUEST ], invocation.reload.preview.fetch("guests"), "the card keeps who the cancellation goes to"
    assert_empty ActionMailer::Base.deliveries
    assert_equal 1, @items["calendar"].size, "and the event is still there"

    invocation.approve!(by: @maya)
    run_call("c2", "calendar_delete", "list" => "calendar", "id" => saved[:id])
    assert_empty @items["calendar"]
    assert_equal "Cancelled: Site visit", ActionMailer::Base.deliveries.sole.subject
  end

  # A delete on one of the agent's own lists goes as its workspace's policy says; on a
  # list it only shares, or one whose owner can't be told, it asks every time, even where everything is approved.
  test "a delete with no guests on her own list runs unasked where everything is approved, and mails nobody" do
    @agent.workspace.update!(approval_policy: "everything")
    saved = save("c1", EVENT)[:result][:saved]

    run_call("c2", "calendar_delete", "list" => "calendar", "id" => saved[:id])

    assert_not @conversation.invocations.find_by!(call_id: "c2").awaiting_person?, "no card under Approve everything"
    assert_empty @items["calendar"]
    assert_empty ActionMailer::Base.deliveries, "nobody to cancel with"
  end

  test "a delete on her own list still waits under a policy that asks, as that policy says" do
    [ [ "others", "c2" ], [ nil, "c3" ] ].each do |policy, call_id|
      @agent.workspace.update!(approval_policy: policy)
      saved = save("c1#{call_id}", EVENT)[:result][:saved]

      assert_equal "waiting", run_call(call_id, "calendar_delete", "list" => "calendar", "id" => saved[:id])[:status], "policy #{policy.inspect}"
      assert @items["calendar"].key?(saved[:id]), "the event is still there under #{policy.inspect}"
    end
  end

  test "a delete on a list shared with her, or one named that isn't hers, waits for a person, even where everything is approved" do
    @agent.workspace.update!(approval_policy: "everything")
    share_caldav_list("robin-tasks")
    caldav_put("robin-tasks", "t1", "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//test//EN\r\nBEGIN:VTODO\r\nUID:t1\r\nSUMMARY:Robin's errand\r\nEND:VTODO\r\nEND:VCALENDAR\r\n".dup)

    assert_equal "waiting", run_call("c1", "calendar_delete", "list" => "robin-tasks", "id" => "t1")[:status]
    assert_equal "waiting", run_call("c2", "calendar_delete", "list" => "not-a-list", "id" => "t1")[:status]
    assert @items["robin-tasks"].key?("t1"), "Robin's task is still there"
  end

  test "a delete on her own list waits, even where everything is approved, when the server can't say whose lists are whose" do
    @agent.workspace.update!(approval_policy: "everything")
    saved = save("c1", EVENT)[:result][:saved]
    stub_request(:propfind, %r{\A#{Regexp.escape(CaldavTestHelper::URL)}}).to_return(status: 503)

    assert_equal "waiting", run_call("c2", "calendar_delete", "list" => "calendar", "id" => saved[:id])[:status]
    assert @items["calendar"].key?(saved[:id]), "the event is still there"
  end

  # Under Approve everything a save or a delete that emails a guest outside the workspace asks,
  # as an outside message does; one that emails nobody outside it runs unasked. An Always with that guest still covers it.
  test "where everything is approved, a save that invites a guest outside the workspace waits for a person; inviting only her runs" do
    @agent.workspace.update!(approval_policy: "everything")

    assert_equal "waiting", run_call("c1", "calendar_save_event", EVENT.merge("invite" => [ GUEST ]))[:status]
    assert @conversation.invocations.find_by!(call_id: "c1").awaiting_person?
    assert_empty ActionMailer::Base.deliveries, "no invitation yet"

    run_call("c2", "calendar_save_event", EVENT.merge("title" => "Desk time", "invite" => [ @maya.email ]))
    assert_not @conversation.invocations.find_by!(call_id: "c2").awaiting_person?, "a member of the workspace is no outside guest"
  end

  test "where everything is approved, a delete on her own list that cancels with a guest outside the workspace waits for a person" do
    @agent.workspace.update!(approval_policy: "everything")
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    ActionMailer::Base.deliveries.clear

    assert_equal "waiting", run_call("c2", "calendar_delete", "list" => "calendar", "id" => saved[:id])[:status]
    assert_equal [ GUEST ], @conversation.invocations.find_by!(call_id: "c2").recipients
    assert_equal 1, @items["calendar"].size, "the event is still there"
    assert_empty ActionMailer::Base.deliveries
  end

  # Guests that can't be read may be outside ones, so where everything is approved the call asks, as
  # Tool::Inviting#asks already does, rather than running and mailing them unasked.
  test "where everything is approved and the event can't be read, a change naming nobody new and a delete on her own list wait" do
    @agent.workspace.update!(approval_policy: "everything")
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    ActionMailer::Base.deliveries.clear
    stub_request(:get, %r{\A#{Regexp.escape(CaldavTestHelper::URL)}/.*\.ics\z}).to_return(status: 503)

    assert_equal "waiting", run_call("c2", "calendar_save_event", { "list" => "calendar", "id" => saved[:id], "start" => "2026-11-24T16:00" })[:status]
    assert_equal "waiting", run_call("c3", "calendar_delete", "list" => "calendar", "id" => saved[:id])[:status]
    assert_empty ActionMailer::Base.deliveries
    assert @items["calendar"].key?(saved[:id]), "the event is still there"
  end

  # Pins today's behaviour.
  # A delete is never "Always" (Tool::CalendarDelete asks even where everything is approved), so an Always with a guest,
  # given on a save, never covers cancelling with them.
  test "where everything is approved, an Always with an outside guest on a save does not cover a delete that cancels with them" do
    @agent.workspace.update!(approval_policy: "everything")
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]), always: "recipient")[:result][:saved]
    assert @agent.permissions.exists?(tool_name: "calendar_save_event", recipient: GUEST), "the Always with that guest was kept"
    ActionMailer::Base.deliveries.clear

    assert_equal "waiting", run_call("c2", "calendar_delete", "list" => "calendar", "id" => saved[:id])[:status]
    assert_equal [ GUEST ], @conversation.invocations.find_by!(call_id: "c2").recipients
    assert @items["calendar"].key?(saved[:id]), "the event is still there"
    assert_empty ActionMailer::Base.deliveries
  end

  # Guests that can't be read may be outside ones, so where everything is approved the call asks whatever was
  # granted, an Always with a guest or an Always for every save (Tool::Inviting#mails_outside?).
  test "where everything is approved and the event can't be read, a change waits despite an Always with its guest and an Always for every save" do
    @agent.workspace.update!(approval_policy: "everything")
    first = save("c1", EVENT.merge("invite" => [ GUEST ]), always: "recipient")[:result][:saved]
    second = save("c2", EVENT.merge("title" => "Walkthrough", "invite" => [ "kim@example.org" ]), always: "agent")[:result][:saved]
    assert @agent.permissions.exists?(tool_name: "calendar_save_event", recipient: GUEST)
    assert @agent.permissions.exists?(tool_name: "calendar_save_event", recipient: "")
    ActionMailer::Base.deliveries.clear
    stub_request(:get, %r{\A#{Regexp.escape(CaldavTestHelper::URL)}/.*\.ics\z}).to_return(status: 503)

    [ [ "c3", first ], [ "c4", second ] ].each do |call_id, saved|
      assert_equal "waiting", run_call(call_id, "calendar_save_event", { "list" => "calendar", "id" => saved[:id], "start" => "2026-11-24T16:00" })[:status], call_id
    end
    assert_empty ActionMailer::Base.deliveries
  end

  # Under any other policy an Always for every save is a person's Always for every save: Agent#allows? reaches it, and
  # Tool::Inviting#mails_outside? reads nothing outside Approve everything, so a change to an event that can't be read
  # runs unasked.
  test "where the install asks before anything, an Always for every save runs a change to an event that can't be read" do
    with_setting(:app, :approvals, "ask") do
      @agent.workspace.update!(approval_policy: nil)
      saved = save("c1", EVENT.merge("invite" => [ GUEST ]), always: "agent")[:result][:saved]
      assert @agent.permissions.exists?(tool_name: "calendar_save_event", recipient: "")
      stub_request(:get, %r{\A#{Regexp.escape(CaldavTestHelper::URL)}/.*\.ics\z}).to_return(status: 503)

      run_call("c2", "calendar_save_event", { "list" => "calendar", "id" => saved[:id], "start" => "2026-11-24T16:00" })
      invocation = @conversation.invocations.find_by!(call_id: "c2")
      assert_not invocation.awaiting_person?, "the Always for every save covers it"
      assert_nil invocation.approval, "no one was asked"
    end
  end

  test "where the install allows everything, a save that invites a guest outside the workspace still runs unasked, as before" do
    with_setting(:app, :approvals, "allow") do
      @agent.workspace.update!(approval_policy: nil)
      run_call("c1", "calendar_save_event", EVENT.merge("invite" => [ GUEST ]))
    end

    assert_not @conversation.invocations.find_by!(call_id: "c1").awaiting_person?
    assert_equal [ GUEST ], ActionMailer::Base.deliveries.sole.to
  end

  test "where everything is approved, an Always with an outside guest covers the next change to that event" do
    @agent.workspace.update!(approval_policy: "everything")
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]), always: "recipient")[:result][:saved]
    ActionMailer::Base.deliveries.clear

    run_call("c2", "calendar_save_event", { "list" => "calendar", "id" => saved[:id], "start" => "2026-11-24T16:00" })
    assert_not @conversation.invocations.find_by!(call_id: "c2").awaiting_person?
    assert_equal [ GUEST ], ActionMailer::Base.deliveries.sole.to
  end

  test "an Always with that guest covers the next change, which then sends unasked" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]), always: "recipient")[:result][:saved]
    ActionMailer::Base.deliveries.clear

    done = run_call("c2", "calendar_save_event", { "list" => "calendar", "id" => saved[:id], "start" => "2026-11-24T16:00" })

    invocation = @conversation.invocations.find_by!(call_id: "c2")
    assert_not invocation.awaiting_person?, "the Always with that guest covers the change"
    assert_equal [ GUEST ], done[:result][:invited][:sent]
    assert_equal [ GUEST ], ActionMailer::Base.deliveries.sole.to
  end

  test "an event with no guests changes without asking, is deleted once allowed, and mails nobody" do
    saved = run_call("c1", "calendar_save_event", EVENT)[:result][:saved]
    assert_nil @conversation.invocations.find_by!(call_id: "c1").asks

    run_call("c2", "calendar_save_event", "list" => "calendar", "id" => saved[:id], "title" => "Site visit, moved")
    assert_nil @conversation.invocations.find_by!(call_id: "c2").asks
    delete_event("c3", saved[:id])
    assert_equal "approve", @conversation.invocations.find_by!(call_id: "c3").approval&.decision, "it waited for the person"

    assert_empty ActionMailer::Base.deliveries
    assert_empty @items["calendar"]
  end

  test "an event someone else organises mails nobody; it changes unasked and is deleted once allowed" do
    caldav_put "calendar", "theirs-1", <<~ICS.gsub("\n", "\r\n")
      BEGIN:VCALENDAR
      VERSION:2.0
      PRODID:-//Apple Inc.//macOS 15.1//EN
      BEGIN:VEVENT
      UID:theirs-1
      DTSTAMP:20261101T120000Z
      DTSTART:20261124T200000Z
      DTEND:20261124T210000Z
      SUMMARY:Their meeting
      ORGANIZER:mailto:chair@example.org
      ATTENDEE;PARTSTAT=ACCEPTED:mailto:#{GUEST}
      END:VEVENT
      END:VCALENDAR
    ICS

    run_call("c1", "calendar_save_event", "list" => "calendar", "id" => "theirs-1", "notes" => "Bring the plans")
    assert_nil @conversation.invocations.find_by!(call_id: "c1").asks
    assert_match "ORGANIZER:mailto:chair@example.org", @items["calendar"]["theirs-1"].last

    run_call("c2", "calendar_delete", "list" => "calendar", "id" => "theirs-1")
    waiting = @conversation.invocations.find_by!(call_id: "c2")
    assert waiting.awaiting_person?
    assert_empty waiting.recipients
    waiting.approve!(by: @maya)
    run_call("c2", "calendar_delete", "list" => "calendar", "id" => "theirs-1")
    assert_not @items["calendar"].key?("theirs-1")
    assert_empty ActionMailer::Base.deliveries, "someone else's meeting is never mailed about from here"
  end

  test "each client's authenticated reply sets that guest's answer on the stored event, and the agent is told" do
    { "Google" => :google, "Outlook" => :outlook, "Apple" => :apple }.each do |client, shape|
      ActionMailer::Base.deliveries.clear
      saved = save("c-#{shape}", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
      uid = "#{saved[:id]}@durable-assistants"

      with_setting(:mail, :authserv_id, RECEIVER) do
        deliver DKIM_PASS + RECEIVED + reply_mail(shape, uid: uid, from: GUEST, partstat: "ACCEPTED")
      end

      attendee = caldav_item("calendar", saved[:id]).events.sole.attendee.sole
      assert_equal "ACCEPTED", attendee.ical_params["partstat"].first.to_s, client
      assert_match(/#{Regexp.escape(GUEST)} accepted Site visit/, @told.last["content"], client)
    end
  end

  test "a guest's reply that proves itself by DKIM, aligned and to this agent, is applied with no receiver report" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    answer_dns({ "example.net" => DKIM_KEY })

    deliver RECEIVED + dkim_signed(reply_mail(:google, uid: "#{saved[:id]}@durable-assistants", from: GUEST, partstat: "ACCEPTED"), domain: "example.net")

    assert_equal "ACCEPTED", Array(caldav_item("calendar", saved[:id]).events.sole.attendee.sole.ical_params["partstat"]).first.to_s
  end

  test "a reply with only X-DKIM lines, or a guest's signed reply sent on from another agent's address, is never applied" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    uid = "#{saved[:id]}@durable-assistants"
    answer_dns({ "example.net" => DKIM_KEY })

    assert_no_changes -> { @items["calendar"][saved[:id]].last } do
      deliver RECEIVED + "X-DKIM: signer='example.net' status='pass' reason=''\r\n" + reply_mail(:google, uid: uid, from: GUEST, partstat: "ACCEPTED")
      deliver RECEIVED + dkim_signed(reply_mail(:google, uid: uid, from: GUEST, partstat: "DECLINED", to: "someone@agents.example"), domain: "example.net")
    end

    assert_equal 2, @told.count { it["content"].include?("was not applied because the sender could not be verified.") }
  end

  # The signature covers only the bottom-most To, so one added above it unsigned is nobody's word.
  test "a guest's reply signed to another address, with this agent's To added above it unsigned, is never applied" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    answer_dns({ "example.net" => DKIM_KEY })
    elsewhere = dkim_signed(reply_mail(:google, uid: "#{saved[:id]}@durable-assistants", from: GUEST, partstat: "DECLINED", to: "someone@agents.example"), domain: "example.net")

    assert_no_changes -> { @items["calendar"][saved[:id]].last } do
      deliver RECEIVED + "To: #{DESK}\r\n" + elsewhere
    end
    assert_includes @told.last["content"], "was not applied because the sender could not be verified."
  end

  test "a matching DMARC pass survives catch-all delivery and applies the reply" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    uid = "#{saved[:id]}@durable-assistants"
    dmarc = "Authentication-Results: #{RECEIVER}; dmarc=pass header.from=example.net\r\n"

    with_setting(:mail, :authserv_id, RECEIVER) do
      reply = reply_mail(:apple, uid: uid, from: GUEST, partstat: "TENTATIVE", to: @agent.email_address)
      inbound = ActionMailbox::InboundEmail.create_and_extract_message_id!(dmarc + RECEIVED + reply)
      inbound.route
      assert inbound.reload.delivered?
    end

    attendee = caldav_item("calendar", saved[:id]).events.sole.attendee.sole
    assert_equal "TENTATIVE", attendee.ical_params["partstat"].first.to_s
    assert_match "answered maybe to Site visit", @told.last["content"]
  end

  {
    "matching From with no authentication results" => [ RECEIVER, RECEIVED ],
    "sender's pass with an untrusted ID" => [ RECEIVER, RECEIVED + "Authentication-Results: relay.example.net; dkim=pass header.d=example.net\r\n" ],
    "sender's pass with a trusted ID below the receiver's" => [ RECEIVER,
      "Authentication-Results: #{RECEIVER}; dkim=fail header.d=example.net\r\n" + RECEIVED + DKIM_PASS ],
    "valid-looking result without a configured receiver" => [ nil, DKIM_PASS + RECEIVED ],
    # MXroute adds none and keeps a sender's: unset trusts nothing.
    "forged DMARC pass without a configured receiver" => [ nil, "Authentication-Results: #{RECEIVER}; dmarc=pass header.from=example.net\r\n" + RECEIVED ],
    "forged DMARC pass in the install's mail host's name, unset" => [ "", "Authentication-Results: #{SMTP}; dmarc=pass header.from=example.net\r\n" + RECEIVED ]
  }.each do |description, (authserv_id, trace)|
    test "a reply with #{description} is shown and never applied" do
      saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
      uid = "#{saved[:id]}@durable-assistants"

      with_setting(:mail, :authserv_id, authserv_id) do
        assert_no_changes -> { @items["calendar"][saved[:id]].last } do
          deliver trace + reply_mail(:apple, uid: uid, from: GUEST, partstat: "DECLINED")
        end
      end

      assert_match "Subject: Declined: Site visit", @told.sole["content"]
      assert_match "was not applied because the sender could not be verified.", @told.sole["content"]
    end
  end

  test "an authenticated reply from someone other than the guest is shown and never applied" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    uid = "#{saved[:id]}@durable-assistants"
    dmarc = "Authentication-Results: #{RECEIVER}; dmarc=pass header.from=example.org\r\n"

    with_setting(:mail, :authserv_id, RECEIVER) do
      assert_no_changes -> { @items["calendar"][saved[:id]].last } do
        deliver dmarc + RECEIVED + reply_mail(:apple, uid: uid, from: "alex@example.org", guest: GUEST, partstat: "DECLINED")
      end
    end

    assert_match "was not applied because the sender could not be verified.", @told.sole["content"]
  end

  test "the same save again sends no second invitation" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]

    done = save("c2", EVENT.merge("id" => saved[:id], "invite" => [ GUEST ]))

    assert_equal 1, ActionMailer::Base.deliveries.size, "the guest is invited once"
    assert_match(/wasn't sent again/, done[:result][:invited][:notSent].to_s + done[:result][:invited][:why].to_s)
  end

  test "the same save again sends nothing after another calendar app reorders the guests" do
    other = "sam@example.org"
    saved = save("c1", EVENT.merge("invite" => [ GUEST, other ]))[:result][:saved]
    stored = caldav_item("calendar", saved[:id])
    event = stored.events.sole
    event.attendee = event.attendee.reverse
    caldav_put("calendar", saved[:id], stored.to_ical)

    done = save("c2", EVENT.merge("id" => saved[:id], "invite" => [ GUEST, other ]))

    assert_equal 1, ActionMailer::Base.deliveries.size, "the guests are invited once"
    assert_match(/wasn't sent again/, done[:result][:invited][:notSent].to_s + done[:result][:invited][:why].to_s)
  end

  test "making an event repeat invites its guests again" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    ActionMailer::Base.deliveries.clear

    done = save("c2", EVENT.merge("id" => saved[:id], "invite" => [ GUEST ], "repeat" => "FREQ=WEEKLY;BYDAY=TU"))

    assert_equal [ GUEST ], done[:result][:invited][:sent]
    assert_match "RRULE:FREQ=WEEKLY;BYDAY=TU", calendar_part(ActionMailer::Base.deliveries.sole).decoded
  end

  test "an agent whose only mail is its address here invites from it, and a guest's answer to it comes back" do
    @account.destroy!
    @agent.reload
    address = @agent.email_address

    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result]

    assert_equal [ GUEST ], saved[:invited][:sent]
    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ address ], mail.from
    assert_equal [ GUEST ], mail.to
    assert_match "ORGANIZER:mailto:#{address}", calendar_part(mail).decoded

    uid = "#{saved[:saved][:id]}@durable-assistants"
    with_setting(:mail, :authserv_id, RECEIVER) do
      receive_inbound_email_from_source(DKIM_PASS + RECEIVED + reply_mail(:google, uid: uid, from: GUEST, partstat: "ACCEPTED", to: address))
    end

    attendee = caldav_item("calendar", saved[:saved][:id]).events.sole.attendee.sole
    assert_equal "ACCEPTED", attendee.ical_params["partstat"].first.to_s
    assert_match(/#{Regexp.escape(GUEST)} accepted Site visit/, @told.last["content"])
  end

  test "in a self-serve workspace an invitation counts against the daily limit for new recipients" do
    @agent.workspace.update!(self_serve: true)
    with_setting(:app, :self_serve_daily_new_recipients, 0) do
      done = save("c1", EVENT.merge("invite" => [ GUEST ]))

      assert_equal "Site visit", done[:result][:saved][:title]
      assert_equal [ GUEST ], done[:result][:invited][:notSent]
      assert_match(/daily limit for new recipients/, done[:result][:invited][:why])
      assert_empty ActionMailer::Base.deliveries
    end
  end

  test "an agent with no mail at all saves the event and says plainly that no invitation went" do
    @account.destroy!
    remove_email_settings
    @agent.reload
    assert_nil @agent.email_address

    done = save("c1", EVENT.merge("invite" => [ GUEST ]))

    assert_equal "Site visit", done[:result][:saved][:title]
    assert_equal [ GUEST ], done[:result][:invited][:notSent]
    assert_match(/has no mail address to send from/, done[:result][:invited][:why])
    assert_empty ActionMailer::Base.deliveries
    assert_not_includes @items["calendar"].values.sole.last, "ORGANIZER"
  end

  test "an SMTP 550 refusal saves the event and says plainly that no invitation was emailed" do
    refusing = Class.new do
      def initialize(_settings = {}) = nil
      def settings = {}
      def deliver!(_mail) = raise(Net::SMTPFatalError, "550 5.1.1 <secret-bcc@example.test>: Recipient address rejected")
    end
    ActionMailer::Base.add_delivery_method :refusing_invite, refusing
    previous = AgentMailer.delivery_method
    AgentMailer.delivery_method = :refusing_invite

    done = save("c1", EVENT.merge("invite" => [ GUEST ]))

    assert_not done[:isError]
    assert_equal "Site visit", done[:result][:saved][:title]
    assert_equal [ GUEST ], done[:result][:invited][:notSent]
    assert_equal "The mail server refused the address (SMTP 550), so no invitation was emailed. Check the address and tell your person it was not sent.",
      done[:result][:invited][:why]
    assert_no_match(/secret-bcc@example\.test|Recipient address rejected/i, done[:result][:invited][:why])
  ensure
    AgentMailer.delivery_method = previous if previous
  end

  test "only Gmail inbox provenance lets Google's receiver result apply a reply, never a result below the boundary" do
    saved = save("c1", EVENT.merge("invite" => [ GUEST ]))[:result][:saved]
    uid = "#{saved[:id]}@durable-assistants"
    connector = @agent.workspace.mcp_servers.create!(user: @agent.workspace.owner, name: "gmail",
      url: "https://gmailmcp.googleapis.com/mcp/v1", oauth_tokens: { "access_token" => "synthetic-access" })
    inbox = @agent.create_gmail_inbox!(mcp_server: connector, enabled_by: @agent.workspace.owner,
      mailbox: @agent.workspace.owner.email, enabled: true, history_id: "101")
    gmail = "https://gmail.googleapis.com/gmail/v1/users/me"
    google_receive = RECEIVED.sub(RECEIVER, "mx.google.com")
    google_pass = DKIM_PASS.sub(RECEIVER, "mx.google.com")
    assert_no_changes -> { @items["calendar"][saved[:id]].last } do
      deliver google_pass + google_receive + reply_mail(:apple, uid: uid, from: GUEST, partstat: "DECLINED")
    end

    stub_request(:get, "#{gmail}/profile").to_return(body: { emailAddress: inbox.mailbox, historyId: "103" }.to_json)
    stub_request(:get, "#{gmail}/history").with(query: { startHistoryId: "101", historyTypes: "messageAdded", labelId: "INBOX" })
      .to_return(body: { historyId: "103", history: [ { messagesAdded: %w[ aligned forged ].map { |id| { message: { id: id } } } } ] }.to_json)
    { "aligned" => google_pass + google_receive, "forged" => google_receive + google_pass }.each do |id, trace|
      raw = trace + reply_mail(:apple, uid: uid, from: GUEST, partstat: id == "aligned" ? "ACCEPTED" : "DECLINED")
      stub_request(:get, "#{gmail}/messages/#{id}").with(query: { format: "raw" })
        .to_return(body: { raw: Base64.urlsafe_encode64(raw, padding: false) }.to_json)
    end

    GmailInboxFetchJob.perform_now(inbox)

    attendee = caldav_item("calendar", saved[:id]).events.sole.attendee.sole
    assert_equal "ACCEPTED", attendee.ical_params["partstat"].first.to_s
    assert_match "accepted Site visit", @told[-2]["content"]
    assert_match "was not applied because the sender could not be verified.", @told.last["content"]
  end

  test "an unexpected error applying a calendar answer is not swallowed silently" do
    @agent.define_singleton_method(:caldav) { raise RuntimeError, "unexpected bug" }
    raw = DKIM_PASS + RECEIVED + reply_mail(:apple, uid: "ev-1@durable-assistants", from: GUEST, partstat: "ACCEPTED")

    with_setting(:mail, :authserv_id, RECEIVER) do
      assert_raises(RuntimeError) { deliver(raw) }
    end
  end

  test "a calendar answer failure in external lookup is reported to Rails.error while the mail still arrives" do
    @agent.define_singleton_method(:caldav) { raise DurableAssistants::Passbolt::Error, "vault offline" }
    raw = DKIM_PASS + RECEIVED + reply_mail(:apple, uid: "ev-2@durable-assistants", from: GUEST, partstat: "ACCEPTED")

    reported = with_setting(:mail, :authserv_id, RECEIVER) do
      capture_errors { deliver(raw) }
    end

    assert_equal 1, @told.size
    matches = reported.select { it[:error].is_a?(DurableAssistants::Passbolt::Error) }
    assert_equal 1, matches.size
    entry = matches.sole
    assert_equal true, entry[:handled]
    assert_equal :warning, entry[:severity]
    assert_equal({ agent_id: @agent.id }, entry[:context].slice(:agent_id))
  end

  test "a non-404 CalDAV failure while reading an event's guests reports to Rails.error while 404 does not" do
    assert_no_error_reported do
      receive("c-missing", "calendar_delete", { "list" => "calendar", "id" => "missing-event" })
    end

    stub_request(:get, "#{CaldavTestHelper::URL}/agent-1/calendar/broken-event.ics")
      .to_return(status: 503, body: "unavailable")
    report = assert_error_reported(RuntimeError) do
      receive("c-broken", "calendar_delete", { "list" => "calendar", "id" => "broken-event" })
    end

    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Caldav::Error"
    assert_equal({ agent_id: @agent.id }, report.context.except(:rails, :controller, :job))
  end

  # GlitchTip 2572 (Lanyard): a delete of a task already gone was reported from its card's preview
  # (Tool::CalendarDelete::Summary), as #1493's unlisted calendar was. A missing item is no fault: the card
  # says it can't show it, the agent hears the server's answer, and nothing is reported. A server fault still is.
  test "a delete of a task already gone draws its card and answers the agent, and reports nothing" do
    assert_no_error_reported do
      assert_equal "waiting", run_call("c-gone", "calendar_delete", "list" => "tasks", "id" => "gone-task")[:status]
      perform_enqueued_jobs(only: InvocationPreviewJob)
    end
    invocation = @conversation.invocations.find_by!(call_id: "c-gone")
    assert_equal "Couldn’t read this calendar item, so its details aren’t shown.", invocation.reload.preview.fetch("unavailable")

    invocation.approve!(by: @maya)
    outcome = nil
    assert_no_error_reported { outcome = run_call("c-gone", "calendar_delete", "list" => "tasks", "id" => "gone-task") }
    assert_equal({ status: "done", result: { error: "Approved, but it failed: No item gone-task in tasks." }, isError: true }, outcome)
  end

  test "a delete's card still reports a calendar server's fault" do
    stub_request(:get, "#{CaldavTestHelper::URL}/agent-1/tasks/broken-task.ics").to_return(status: 503, body: "unavailable")
    run_call("c-broken-card", "calendar_delete", "list" => "tasks", "id" => "broken-task")

    assert_error_reported(DurableAssistants::Caldav::Error) { perform_enqueued_jobs(only: InvocationPreviewJob) }
  end

  private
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
    def calendar_part(mail) = mail.all_parts.find { it.mime_type == "text/calendar" }

    def deliver(raw) = ReceivedMail.new(Mail.new(raw), message_id: "r-#{SecureRandom.hex(4)}@example.net").deliver_to(@agent)

    # A guest's answer, in the shape its own client writes (RESEARCH.md).
    def reply_mail(shape, uid:, from:, partstat:, guest: from, to: DESK)
      Mail.new(from: from, to: to, subject: "#{partstat.capitalize}: Site visit", date: Time.utc(2026, 11, 19, 14, 30),
        message_id: "<#{SecureRandom.hex(6)}@example.net>").tap do |mail|
        mail.content_type = "text/calendar; charset=UTF-8; method=REPLY"
        mail.body = reply_body(shape, uid: uid, from: guest, partstat: partstat)
      end.to_s
    end

    def reply_body(shape, uid:, from:, partstat:)
      case shape
      when :google then <<~ICS
        BEGIN:VCALENDAR
        PRODID:-//Google Inc//Google Calendar 70.9054//EN
        VERSION:2.0
        CALSCALE:GREGORIAN
        METHOD:REPLY
        BEGIN:VEVENT
        DTSTART:20261124T200000Z
        DTEND:20261124T210000Z
        DTSTAMP:20261119T143012Z
        ORGANIZER;CN=Maya:mailto:#{DESK}
        UID:#{uid}
        ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=REQ-PARTICIPANT;PARTSTAT=#{partstat};CN=Lee
         ;X-NUM-GUESTS=0:mailto:#{from}
        SEQUENCE:0
        STATUS:CONFIRMED
        SUMMARY:Site visit
        TRANSP:OPAQUE
        END:VEVENT
        END:VCALENDAR
      ICS
      when :outlook then <<~ICS
        BEGIN:VCALENDAR
        PRODID:Microsoft Exchange Server 2010
        VERSION:2.0
        METHOD:REPLY
        BEGIN:VTIMEZONE
        TZID:Eastern Standard Time
        BEGIN:STANDARD
        DTSTART:16011104T020000
        TZOFFSETFROM:-0400
        TZOFFSETTO:-0500
        RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=1SU;BYMONTH=11
        END:STANDARD
        BEGIN:DAYLIGHT
        DTSTART:16010311T020000
        TZOFFSETFROM:-0500
        TZOFFSETTO:-0400
        RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=2SU;BYMONTH=3
        END:DAYLIGHT
        END:VTIMEZONE
        BEGIN:VEVENT
        ORGANIZER;CN=Maya:mailto:#{DESK}
        ATTENDEE;PARTSTAT=#{partstat};CN=Lee Chen:mailto:#{from}
        CLASS:PUBLIC
        PRIORITY:5
        DTSTART;TZID=Eastern Standard Time:20261124T150000
        DTEND;TZID=Eastern Standard Time:20261124T160000
        TRANSP:OPAQUE
        UID:#{uid}
        DTSTAMP:20261119T143012Z
        SEQUENCE:0
        SUMMARY:#{partstat.capitalize}: Site visit
        X-MICROSOFT-CDO-BUSYSTATUS:TENTATIVE
        X-MICROSOFT-DISALLOW-COUNTER:FALSE
        END:VEVENT
        END:VCALENDAR
      ICS
      when :apple then <<~ICS
        BEGIN:VCALENDAR
        PRODID:-//Apple Inc.//macOS 15.1//EN
        VERSION:2.0
        CALSCALE:GREGORIAN
        METHOD:REPLY
        BEGIN:VEVENT
        UID:#{uid}
        DTSTAMP:20261119T143012Z
        DTSTART;TZID=America/New_York:20261124T150000
        DTEND;TZID=America/New_York:20261124T160000
        SUMMARY:Site visit
        SEQUENCE:0
        ORGANIZER;CN="Maya":mailto:#{DESK}
        ATTENDEE;CN="Lee Chen";CUTYPE=INDIVIDUAL;EMAIL="#{from}";PARTSTAT=#{partstat}
         :mailto:#{from}
        REQUEST-STATUS:2.0;Success
        END:VEVENT
        END:VCALENDAR
      ICS
      end.gsub("\n", "\r\n")
    end

    # A save whose guests are outside the install waits for the person, as it
    # did before; the invitation goes only once they allow it.
    def save(call_id, arguments, always: nil) = allowed(call_id, "calendar_save_event", arguments, always: always)

    def delete_event(call_id, id) = allowed(call_id, "calendar_delete", { "list" => "calendar", "id" => id })

    def allowed(call_id, tool, arguments, always: nil)
      outcome = run_call(call_id, tool, arguments)
      invocation = @conversation.invocations.find_by!(call_id: call_id)
      return outcome unless invocation.awaiting_person?
      invocation.approve!(by: @maya, always: always)
      run_call(call_id, tool, arguments)
    end

    def receive(call_id, tool, arguments)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end

    def run_call(call_id, tool, arguments)
      receive(call_id, tool, arguments)
      perform_enqueued_jobs(only: InvocationCallJob)
      receive(call_id, tool, arguments)
    end
end
