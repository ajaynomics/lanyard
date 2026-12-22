require "application_system_test_case"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"

# GO list row 9, at a phone's width: a self-serve owner types "remind me at
# 3 and email me", her assistant sets a reminder (a VTODO with an alarm on her
# own task list), the clock mails it to the assistant when it comes due
# (AlarmMailer), it wakes her, and she emails her owner. Nothing waits on a
# card: her owner asked for it. Every name is made up; the calendar server is
# a stand-in (CaldavTestHelper), the sidecar is stubbed, and the assistant's
# calls arrive as the sidecar makes them (Invocation.receive).
class ReminderEmailsOwnerTest < ApplicationSystemTestCase
  include AgentTestHelper, CaldavTestHelper, EmailTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  EASTERN = "Eastern Time (US & Canada)"
  OWNER = "mara.quill@example.com"

  setup do
    install_sidecar_settings
    install_email_settings
    ActionMailer::Base.deliveries.clear
    @items = install_caldav
    sign_in_via_ajent(subject: "owner-mara", email: OWNER, name: "Mara Quill")
    @owner = User.find_by!(oidc_sub: "owner-mara") # tenancy-ok: the signed-in person
    @agent = @owner.agents.sole
    @agent.update!(name: "Wren", time_zone: EASTERN, caldav_username: "agent-1", caldav_password: "app-password", alarms_read_until: Time.current)
    @agent.workspace.update!(self_serve: true)
    @agent.user.update!(username: "mara")
    @conversation = create_conversation(@agent)
    stub_sidecar
    @due = 2.hours.from_now.in_time_zone(EASTERN).change(sec: 0)
  end

  teardown do
    remove_caldav
    remove_email_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
    page.current_window.resize_to(1400, 1400)
  end

  test "at 390 her reminder comes due, wakes her assistant, and the email to her owner goes with no card" do
    page.current_window.resize_to(390, 844)

    @conversation.submit("Remind me at #{@due.strftime("%-l:%M %P")} to call the vet, and email me then.", request_id: "asked", author: @owner, typed: true)
    reminder = { "at" => @due.strftime("%Y-%m-%dT%H:%M"), "title" => "Call the vet", "prompt" => "Email your owner at #{OWNER}: call the vet." }
    assert_not calls("c-remind", "add_routine", reminder).awaiting_person?, "she asked for it herself"
    perform_enqueued_jobs(only: InvocationCallJob)
    task = caldav_item("tasks", @items["tasks"].keys.sole).todos.sole
    assert_equal 1, task.alarms.size, "a VTODO with an alarm on her own list"

    travel_to(@due + 30.seconds) { perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now } }
    alarm = ActionMailer::Base.deliveries.sole
    assert_equal [ @agent.email_address ], alarm.to, "the clock mails her assistant"
    ActionMailer::Base.deliveries.clear

    travel_to(@due + 40.seconds) do
      receive_inbound_email_from_source(alarm.to_s)
      assert_includes @told.last["content"], "Email your owner at #{OWNER}: call the vet.", "the reminder woke her"

      email = calls("c-email", "send_email", "to" => [ OWNER ], "subject" => "Call the vet", "body" => "It's time to call the vet.")
      assert_not email.awaiting_person?, "no card: her owner asked for this email"
      perform_enqueued_jobs(only: InvocationCallJob)
    end

    sent = ActionMailer::Base.deliveries.find { it.to == [ OWNER ] }
    assert sent, "her owner got the email"
    assert_equal "Call the vet", sent.subject

    visit approvals_path
    assert_no_text "Send this email?"
    visit root_path
    assert_selector ".home-card h2", text: "Wren"
    assert_no_text "Send this email?"
  end

  private
    # Her assistant's call, as the sidecar makes it.
    def calls(call_id, tool, arguments)
      @conversation.reload
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: call_id)
    end

    def stub_sidecar
      @told = []
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [], queued: [] }.to_json)
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
      stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
        .to_return { |request| @told << JSON.parse(request.body); { status: 202, body: { id: @told.size, status: "queued" }.to_json } }
      stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(body: { rung: true }.to_json)
      stub_request(:get, %r{#{SIDECAR}/v1/models}).to_return(body: { models: [] }.to_json)
      stub_request(:get, %r{#{SIDECAR}/v1/subscriptions/}).to_return(body: { connected: false, version: 1 }.to_json)
    end
end
