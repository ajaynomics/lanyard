require "application_system_test_case"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"

# Invocation 54 on a live install, end to end: the owner allows an add_routine card
# from Needs you, the reminder is written to her agent's calendar at once (not
# into the address book listed ahead of it), it fires at its time, and no
# second card is left behind.
class RoutineCardTest < ApplicationSystemTestCase
  include AgentTestHelper, CaldavTestHelper, EmailTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  PROMPT = "Tell your owner: it's time.".freeze

  setup do
    install_sidecar_settings
    install_email_settings
    ActionMailer::Base.deliveries.clear
    @items = install_caldav
    add_caldav_address_book
    mock_ajent_auth
    visit "/auth/ajent/callback"
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @owner.agents.sole
    @agent.update!(time_zone: "Eastern Time (US & Canada)", caldav_username: "agent-1", caldav_password: "app-password",
      alarms_read_until: Time.current)
    @conversation = create_conversation(@agent)
    # Two hours ahead, to the minute, in the agent's zone: the card is answered now, in a real browser.
    @due = 2.hours.from_now.utc.change(sec: 0)
    @arguments = { "at" => @due.in_time_zone("Eastern Time (US & Canada)").strftime("%Y-%m-%dT%H:%M"), "prompt" => PROMPT }
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [], queued: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    @told = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
      .to_return { |request| @told << JSON.parse(request.body); { status: 202, body: { id: @told.size, status: "queued" }.to_json } }
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/wakes").to_return(body: { rung: true }.to_json)
  end

  teardown do
    remove_caldav
    remove_email_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "allowing an add_routine card writes the reminder at once, it fires at its time, and no second card is left" do
    call
    assert invocation.awaiting_person?

    visit approval_path(invocation)
    click_on "Allow once"
    assert_current_path approvals_path
    assert_text "Allowed."

    # The sidecar asks again once rung, and the job writes it.
    perform_enqueued_jobs(only: InvocationWakeJob)
    call
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal "succeeded", invocation.reload.state
    assert_empty @items["contacts"]
    task = caldav_item("tasks", @items["tasks"].keys.sole).todos.sole
    assert_equal @due, task.due.value.utc

    travel_to(@due + 30.seconds) { perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now } }
    reminder = ActionMailer::Base.deliveries.sole
    assert_equal [ @agent.email_address ], reminder.to
    travel_to(@due + 40.seconds) { receive_inbound_email_from_source(reminder.to_s) }
    assert_match PROMPT, @told.last["content"].to_s, "she wakes with it"

    assert_empty @conversation.invocations.awaiting_person, "no second card"
    visit approvals_path
    assert_no_selector "#approvals a[href='#{approval_path(invocation)}']"
  end

  private
    def invocation = @conversation.invocations.find_by!(call_id: "call_1")

    def call
      payload = invocation_payload(@conversation, tool: "add_routine", arguments: @arguments, call_id: "call_1")
      Invocation.receive(@conversation, task_id: 7, call_id: "call_1", tool: "add_routine", arguments: @arguments, digest: payload[:digest])
    end
end
