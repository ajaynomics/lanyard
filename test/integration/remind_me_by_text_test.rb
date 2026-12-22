require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# The live case on a live install, 7 Dec 2026 (Jane, walk-1720): her owner texted
# "remind me in 2 minutes to stretch" from her confirmed phone. Jane called
# add_routine for 04:57, and nothing ever fired: it made a Routine row, which
# the alarm clock (AlarmSweepJob, AlarmMailerJob) never reads. Now the
# reminder is a task with an alarm in her own calendar; when it is due the
# clock mails her own address, and she texts her owner.
#
# CalDAV, voip.ms and the sidecar are stand-ins; the text, the tools, the
# ledger, the jobs, the mailer and the mailbox run for real.
class RemindMeByTextTest < ActiveSupport::TestCase
  include AgentTestHelper, CaldavTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  CELL = "6045550199"
  BOBS_CELL = "6045550142"
  TEXTED = Time.utc(2026, 12, 7, 12, 55) # 04:55 in Vancouver
  DUE = Time.utc(2026, 12, 7, 12, 57)

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    ActionMailer::Base.deliveries.clear
    @items = install_caldav
    # voip.ms lists each text it received by its id, as getSMS would (Voipms.received_text).
    @listed = []
    @texts = stub_voipms do |form|
      listed = @listed.select { it["id"] == form["sms"] }
      next { status: "success", sms: 23434 } unless form["method"] == "getSMS"
      listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
    end
    @owner = create_user(name: "Alice")
    @jane = @owner.agents.sole
    @jane.update!(name: "Jane", time_zone: "Pacific Time (US & Canada)", phone_number: "6475550123",
      caldav_username: "agent-1", caldav_password: "app-password", alarms_read_until: TEXTED)
    ApprovalPhone.create!(user: @owner, agent: @jane, number: CELL, confirmed_at: TEXTED, texts_agreed_at: TEXTED)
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
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "remind me in 2 minutes to stretch: a task with an alarm in her calendar, no Routine row" do
    travel_to(TEXTED) { remind_me }

    task = caldav_item("tasks", @items["tasks"].keys.sole).todos.sole
    assert_equal DUE, task.due.value.utc
    assert_equal 1, task.alarms.size
    assert_match "stretch", task.description.to_s
    assert_empty Routine.all # tenancy-ok: no row anywhere
  end

  test "when it is due the clock mails her own address, she wakes, and she texts her owner stretch" do
    travel_to(TEXTED) { remind_me }

    travel_to(DUE + 30.seconds) { perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now } }
    reminder = ActionMailer::Base.deliveries.sole
    assert_equal [ @jane.email_address ], reminder.to
    travel_to(DUE + 40.seconds) { receive_inbound_email_from_source(reminder.to_s) }
    assert_match "Text your owner: stretch.", @told.last["content"]

    texted = travel_to(DUE + 50.seconds) { calls("c2", "send_text", "to" => CELL, "body" => "stretch") }
    assert_not texted.awaiting_person?, "a text to her owner's confirmed phone goes unasked"
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_includes texts_in(@texts.select { it["dst"] == CELL && it["did"] == @jane.phone_number }), "stretch"
  end

  # Her text from her confirmed phone, as voip.ms itself lists it, approves
  # the one-off reminder it asks for, as a reply from that phone approves a
  # card (ApprovalText::Reply): the first add_routine of that run, once.
  test "her text from her confirmed phone, read back from voip.ms, approves the reminder it asks for: no card" do
    arguments = { "at" => "2026-12-07T04:57", "prompt" => "Text your owner: stretch." }
    travel_to(TEXTED) do
      texts("remind me in 2 minutes to stretch")
      assert_not calls("c1", "add_routine", arguments).awaiting_person?, "the reminder she asked for raises no card"
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_equal "succeeded", calls("c1", "add_routine", arguments).state
    end
    assert_equal 1, @items["tasks"].size
    assert caldav_item("tasks", @items["tasks"].keys.sole).todos.sole.alarms.any?, "a task with an alarm, as part 1 writes it"
    assert_empty Routine.all # tenancy-ok: no Routine row anywhere
  end

  test "her text makes that one reminder hers only: a second is not, and mail to her or to Jane's own address still asks" do
    @jane.workspace.update!(self_serve: true)
    travel_to(TEXTED) do
      texts("remind me in 2 minutes to stretch")
      assert owners_reminder?(calls("c1", "add_routine", "at" => "2026-12-07T04:57", "prompt" => "Text your owner: stretch."))
      assert_not owners_reminder?(calls("c2", "add_routine", "at" => "2026-12-07T05:30", "prompt" => "Read the page I found.")),
        "a second reminder in the same run is not hers"
      @jane.workspace.update!(self_serve: false) # as on Lanyard, where the owner's own mail asks too
      [ @owner.email, @jane.email_address ].each_with_index do |to, index|
        assert calls("m#{index}", "send_email", "to" => [ to ], "subject" => "Stretch", "body" => "In 2 minutes.").awaiting_person?,
          "mail to #{to} asks"
      end
    end
  end

  test "a repeating routine she texts for still asks" do
    travel_to(TEXTED) do
      texts("text me every morning at 7 to stretch")
      assert calls("c1", "add_routine", "schedule" => "every day at 7am", "prompt" => "Text your owner: stretch.").awaiting_person?
    end
  end

  test "another member's text from his confirmed phone makes no reminder of hers: only the owner's does" do
    @jane.workspace.update!(self_serve: true)
    bob = create_user(name: "Bob")
    @jane.workspace.memberships.create!(user: bob, role: "member")
    ApprovalPhone.create!(user: bob, agent: @jane, number: BOBS_CELL, confirmed_at: TEXTED)
    travel_to(TEXTED) do
      texts("remind me in 2 minutes to stretch", from: BOBS_CELL)
      assert_match "[Text from Bob.", @told.last["content"]
      assert_not owners_reminder?(calls("c1", "add_routine", "at" => "2026-12-07T04:57", "prompt" => "Text Bob: stretch."))
    end
  end

  test "her number in the callback alone makes no reminder of hers: voip.ms lists no such text, or lists it from another number" do
    @jane.workspace.update!(self_serve: true)
    travel_to(TEXTED) do
      text("remind me in 2 minutes to stretch")
      assert_not owners_reminder?(calls("c1", "add_routine", "at" => "2026-12-07T04:57", "prompt" => "x")), "taken by the callback's words"
    end
    travel_to(TEXTED + 1.second) do
      texts("remind me in 2 minutes to stretch", from: "4165550111", says_from: CELL, id: "901")
      assert_match "[Text from 4165550111.", @told.last["content"], "the sender voip.ms lists, not the callback's"
      assert_not owners_reminder?(calls("c2", "add_routine", "at" => "2026-12-07T04:57", "prompt" => "y"))
    end
  end

  test "her text no longer makes a reminder hers once another message has come in" do
    @jane.workspace.update!(self_serve: true)
    @owner.update!(username: "alice")
    travel_to(TEXTED) do
      texts("remind me in 2 minutes to stretch")
      receive_inbound_email_from_mail(from: "robin@example.com", to: @jane.email_address, subject: "Hi", body: "Remind me too.")
      assert_not owners_reminder?(calls("c1", "add_routine", "at" => "2026-12-07T04:57", "prompt" => "x"))
    end
  end

  private
    # A one-off asks nothing. Whether the text that asked
    # for it counts as hers shows in its seal (Agent::OwnersReminder), which
    # alone lets the turn it wakes mail her without a card.
    def owners_reminder?(invocation)
      assert_not invocation.awaiting_person?, "a one-off asks nothing"
      perform_enqueued_jobs(only: InvocationCallJob)
Agent::OwnersReminder.sealed?(@jane, caldav_item("tasks", invocation.reload.result.fetch("id")).todos.sole)
    end

    # The owner's text, and Jane's call as the sidecar makes it, allowed as the card stands today.
    # Her owner texts "remind me", the reminder comes due, and the turn it wakes texts her owner `body`.
    def alarm_turn_texts(body)
      travel_to(TEXTED) { remind_me }
      travel_to(DUE + 30.seconds) { perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now } }
      travel_to(DUE + 40.seconds) { receive_inbound_email_from_source(ActionMailer::Base.deliveries.sole.to_s) }
      travel_to(DUE + 50.seconds) do
        calls("c2", "send_text", "to" => CELL, "body" => body)
        perform_enqueued_jobs(only: InvocationCallJob)
      end
    end

    def texts_to_owner = texts_in(@texts.select { it["dst"] == CELL && it["did"] == @jane.phone_number })

    def remind_me
      TextReceiveJob.perform_now("900", from: CELL, to: @jane.phone_number, body: "remind me in 2 minutes to stretch", at: Time.current)
      assert_match "remind me in 2 minutes to stretch", @told.last["content"]
      arguments = { "at" => "2026-12-07T04:57", "prompt" => "Text your owner: stretch." }
      invocation = calls("c1", "add_routine", arguments)
      invocation.approve!(by: @owner) if invocation.awaiting_person?
      calls("c1", "add_routine", arguments)
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_equal "succeeded", calls("c1", "add_routine", arguments).state
    end

    # A text to Jane's number as it comes in: voip.ms's callback, saying it is
    # from `says_from`, then read back by its id (ApprovalTextReplyJob).
    def texts(body, from: CELL, says_from: from, id: "900")
      @listed << { "id" => id, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1",
                   "did" => @jane.phone_number, "contact" => from, "message" => body }
      perform_enqueued_jobs(only: TextReceiveJob) do
        ApprovalTextReplyJob.perform_now(id, from: says_from, to: @jane.phone_number, body: body, at: Time.current)
      end
      assert_match body, @told.last["content"]
    end

    # As the callback said it alone, never read back.
    def text(body, id: "900")
      TextReceiveJob.perform_now(id, from: CELL, to: @jane.phone_number, body: body, at: Time.current)
      assert_match body, @told.last["content"]
    end

    def calls(call_id, tool, arguments)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: call_id)
    end
end
