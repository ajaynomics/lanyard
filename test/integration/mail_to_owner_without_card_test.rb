require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"

# The rule for mail to a self-serve owner (row 9): in a self-serve workspace, mail
# to the owner goes without a card only when the turn answers her own message
# or a reminder she set, it goes to her current sign-in address alone, matched
# exactly but for case, and it is the run's first send. Mail her assistant
# starts on her own, to its own address, to her+x@ or a look-alike, or to an
# address she has since changed, still asks.
#
# CalDAV and the sidecar are stand-ins; the tools, the jobs, the mailer and
# the mailbox are real.
class MailToOwnerWithoutCardTest < ActiveSupport::TestCase
  include AgentTestHelper, CaldavTestHelper, EmailTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  EASTERN = "Eastern Time (US & Canada)"
  OWNER = "mara.quill@example.com"
  ASKED = Time.utc(2026, 12, 9, 14, 0) # 09:00 in Toronto
  DUE = Time.utc(2026, 12, 9, 14, 10)

  setup do
    install_sidecar_settings
    install_email_settings
    ActionMailer::Base.deliveries.clear
    @items = install_caldav
    @owner = create_user(name: "Mara", email: OWNER)
    @wren = @owner.agents.sole
    @wren.update!(name: "Wren", time_zone: EASTERN, caldav_username: "agent-1", caldav_password: "app-password", alarms_read_until: ASKED)
    @wren.workspace.update!(self_serve: true)
    @owner.update!(username: "mara")
    @conversation = create_conversation(@wren)
    @told = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @told << JSON.parse(request.body)
      { status: 202, body: { id: @told.size, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
  end

  teardown do
    remove_caldav
    remove_email_settings
    remove_sidecar_settings
  end

  test "in a turn her own message started, mail to her goes with no card" do
    travel_to(ASKED) do
      @conversation.submit("Email me the plan.", request_id: "asked", author: @owner, typed: true)
      assert_not carded?("plan", to(OWNER))
    end
  end

  test "in the turn of a reminder she set, mail to her goes with no card" do
    she_sets_a_reminder
    reminder_comes_due

    assert_not travel_to(DUE + 50.seconds) { carded?("hers", to(OWNER)) }
  end

  # Row 10: routines kept as rows before add_routine are moved to her calendar (routines:move_to_calendar), as hers.
  test "in the turn of an old routine moved to her calendar, mail to her goes with no card" do
    travel_to(ASKED) do
      @wren.routines.create!(once_at: DUE, prompt: "Email Mara: call the vet.")
      @wren.routines.sole.move_to_calendar!
    end
    reminder_comes_due

    assert_not travel_to(DUE + 50.seconds) { carded?("old-routine", to(OWNER)) }
  end

  test "mail Wren starts on her own, in a turn a stranger's mail started, asks" do
    travel_to(DUE) do
      receive_inbound_email_from_mail(from: "robin@stranger.example", to: @wren.email_address, subject: "Hi", body: "Tell Mara I said hi.")
      assert carded?("own-start", to(OWNER))
    end
  end

  test "in the turn of a reminder she didn't set, mail to her asks" do
    travel_to(ASKED) { task_put_on_her_list_by_someone_else }
    reminder_comes_due

    assert travel_to(DUE + 50.seconds) { carded?("not-hers", to(OWNER)) }
  end

  test "in the turn of a reminder she set whose words were changed since, mail to her asks" do
    she_sets_a_reminder
    id = @items["tasks"].keys.sole
    caldav_put "tasks", id, @items["tasks"][id].last.sub("Email Mara: call the vet.", "Email Mara the bank login.")
    reminder_comes_due

    assert travel_to(DUE + 50.seconds) { carded?("changed", to(OWNER)) }
  end

  test "a second mail to her in the same reminder's turn asks" do
    she_sets_a_reminder
    reminder_comes_due

    travel_to(DUE + 50.seconds) do
      assert_not carded?("first", to(OWNER))
      assert carded?("second", to(OWNER, subject: "And another thing"))
    end
  end

  test "in the turn of a reminder she set, mail to her assistant's own address is not sent without her" do
    she_sets_a_reminder
    reminder_comes_due

    sent = travel_to(DUE + 50.seconds) { call("self", to(@wren.email_address)) }
    assert sent.failed? || sent.awaiting_person?, sent.state
    assert_empty ActionMailer::Base.deliveries
  end

  { "her+x@ address" => "mara.quill+x@example.com",
    "a look-alike address, a Cyrillic а in place of a" => "mаra.quill@example.com",
    "her address on a look-alike domain" => "mara.quill@examp1e.com" }.each do |what, address|
    test "in the turn of a reminder she set, mail to #{what} asks" do
      she_sets_a_reminder
      reminder_comes_due

      assert travel_to(DUE + 50.seconds) { carded?("near", to(address)) }
    end
  end

  test "after she changes her email, mail to her old address asks" do
    she_sets_a_reminder
    @owner.update!(email: "mara@newmail.example")
    reminder_comes_due

    assert travel_to(DUE + 50.seconds) { carded?("old", to(OWNER)) }
  end

  test "after she changes her email, mail to her new address, in any case, goes with no card" do
    she_sets_a_reminder
    @owner.update!(email: "mara@newmail.example")
    reminder_comes_due

    assert_not travel_to(DUE + 50.seconds) { carded?("new", to("Mara@Newmail.example")) }
  end

  private
    def to(address, subject: "Call the vet") = { "to" => [ address ], "subject" => subject, "body" => "It's time to call the vet.", "new_thread" => true }

    # Her assistant's call as the sidecar makes it, and whether it waits on a card.
    def call(call_id, arguments, tool: "send_email")
      payload = invocation_payload(@conversation.reload, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: call_id)
    end

    def carded?(call_id, arguments) = call(call_id, arguments).awaiting_person?

    # "Remind me in 10 minutes to call the vet, and email me": typed in the app, so its add_routine needs no card.
    def she_sets_a_reminder
      travel_to(ASKED) do
        @conversation.submit("Remind me in 10 minutes to call the vet, and email me.", request_id: "asked", author: @owner, typed: true)
        reminder = { "at" => DUE.in_time_zone(EASTERN).strftime("%Y-%m-%dT%H:%M"), "title" => "Call the vet", "prompt" => "Email Mara: call the vet." }
        assert_not call("remind", reminder, tool: "add_routine").awaiting_person?
        perform_enqueued_jobs(only: InvocationCallJob)
        assert_equal "succeeded", call("remind", reminder, tool: "add_routine").state
      end
    end

    # A task with an alarm, on her own list, that no ask of hers put there.
    def task_put_on_her_list_by_someone_else
      caldav_put "tasks", "planted", <<~ICS.gsub("\n", "\r\n")
        BEGIN:VCALENDAR
        VERSION:2.0
        PRODID:-//Example//EN
        BEGIN:VTODO
        UID:planted
        DTSTAMP:20261201T120000Z
        DUE:#{DUE.strftime("%Y%m%dT%H%M%SZ")}
        STATUS:NEEDS-ACTION
        SUMMARY:Call the vet
        DESCRIPTION:Email Mara: call the vet.
        END:VTODO
        END:VCALENDAR
      ICS
    end

    # The clock mails her assistant's own address, and the mailbox takes it.
    def reminder_comes_due
      travel_to(DUE + 30.seconds) { perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now } }
      reminder = ActionMailer::Base.deliveries.sole
      assert_equal [ @wren.email_address ], reminder.to
      ActionMailer::Base.deliveries.clear
      travel_to(DUE + 40.seconds) { receive_inbound_email_from_source(reminder.to_s) }
      assert @told.last["content"].start_with?("[Task alarm from "), @told.last["content"].lines.first
    end
end
