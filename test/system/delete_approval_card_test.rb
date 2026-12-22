require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# Approval cards for calendar deletes look up the item before asking and show
# its title, date/due, list display name, repeat rule and first line of notes —
# never raw CalDAV list ids or item ids (#delete-card).
class DeleteApprovalCardTest < ApplicationSystemTestCase
  include AgentTestHelper
  include CaldavTestHelper
  include ActiveJob::TestHelper

  EASTERN = "Eastern Time (US & Canada)".freeze

  setup do
    install_sidecar_settings
    @items = install_caldav
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @owner.agents.sole
    @agent.update!(time_zone: EASTERN, caldav_username: "agent-1", caldav_password: "app-password")
    @conversation = create_conversation(@agent)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [], queued: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/12/(submissions|wakes)}).to_return(body: { rung: true }.to_json)
  end

  teardown do
    remove_caldav
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a calendar task delete card shows the task details and list name, never raw ids, and deletes once allowed" do
    caldav_put "tasks-562738fe71", "task-998877", <<~ICS.gsub("\n", "\r\n")
      BEGIN:VCALENDAR
      VERSION:2.0
      PRODID:-//Test//EN
      BEGIN:VTODO
      UID:task-998877
      SUMMARY:Pay hydro bill
      DUE;TZID=America/Toronto:20261215T093000
      RRULE:FREQ=MONTHLY;BYMONTHDAY=1
      DESCRIPTION:Account ending in 4201\\nSecond line not shown
      STATUS:NEEDS-ACTION
      END:VTODO
      END:VCALENDAR
    ICS

    invocation = receive_delete("tasks-562738fe71", "task-998877")

    visit approvals_path
    within("#approvals") do
      assert_text "Delete “Pay hydro bill”?"
      assert_no_text "tasks-562738fe71"
      assert_no_text "task-998877"
    end

    visit approval_path(invocation)
    assert_selector ".approval .ui-card__title", text: "Delete “Pay hydro bill”?"
    assert_no_text "Delete the event?"
    assert_selector "dt", text: "Title"
    assert_selector "dd", text: "Pay hydro bill"
    assert_selector "dt", text: "Due"
    assert_selector "dd", text: /Tue.*15.*Dec.*9:30 AM/i
    assert_selector "dt", text: "List"
    assert_selector "dd", text: "Personal"
    assert_selector "dt", text: "Repeats"
    assert_selector "dd", text: "Every month on day 1"
    assert_selector "dt", text: "Notes"
    assert_selector "dd", text: "Account ending in 4201"
    assert_no_text "Second line not shown"
    assert_no_text "tasks-562738fe71"
    assert_no_text "task-998877"

    click_button "Allow once"
    assert_text "Allowed."
    assert_equal "approved", invocation.reload.state
    receive_delete("tasks-562738fe71", "task-998877")
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal "succeeded", invocation.reload.state
    assert_empty @items["tasks-562738fe71"]
  end

  test "a calendar event delete card shows the event details and calendar name, never raw ids" do
    caldav_put "cal-89ab12cd34", "evt-445566", <<~ICS.gsub("\n", "\r\n")
      BEGIN:VCALENDAR
      VERSION:2.0
      PRODID:-//Test//EN
      BEGIN:VEVENT
      UID:evt-445566
      SUMMARY:Design review
      DTSTART;TZID=America/Toronto:20261214T140000
      DTEND;TZID=America/Toronto:20261214T150000
      RRULE:FREQ=WEEKLY;BYDAY=MO,WE
      DESCRIPTION:Bring the mockups\\nExtra private notes
      END:VEVENT
      END:VCALENDAR
    ICS

    invocation = receive_delete("cal-89ab12cd34", "evt-445566")

    visit approval_path(invocation)
    assert_selector ".approval .ui-card__title", text: "Delete “Design review”?"
    assert_selector "dt", text: "Title"
    assert_selector "dd", text: "Design review"
    assert_selector "dt", text: "When"
    assert_selector "dd", text: /Mon.*14.*Dec.*2:00 PM.*3:00 PM/i
    assert_selector "dt", text: "Calendar"
    assert_selector "dd", text: "Work"
    assert_selector "dt", text: "Repeats"
    assert_selector "dd", text: "Every week on Monday and Wednesday"
    assert_selector "dt", text: "Notes"
    assert_selector "dd", text: "Bring the mockups"
    assert_no_text "Extra private notes"
    assert_no_text "cal-89ab12cd34"
    assert_no_text "evt-445566"
  end

  test "when the calendar lookup fails, the card says it couldn’t read the item and never shows a bare id" do
    missing = receive_delete("tasks-562738fe71", "missing-112233", call_id: "c_missing")
    stub_request(:get, "#{CaldavTestHelper::URL}/agent-1/tasks-562738fe71/err-334455.ics").to_return(status: 500)
    broken = receive_delete("tasks-562738fe71", "err-334455", call_id: "c_broken")

    visit approvals_path
    within("#approvals") do
      assert_text "Delete this calendar item?"
      assert_no_text "tasks-562738fe71"
      assert_no_text "missing-112233"
      assert_no_text "err-334455"
    end

    [ missing, broken ].each do |invocation|
      visit approval_path(invocation)
      assert_selector ".approval .ui-card__title", text: "Delete this calendar item?"
      assert_text "Couldn’t read this calendar item, so its details aren’t shown."
      assert_no_text "tasks-562738fe71"
      assert_no_text "missing-112233"
      assert_no_text "err-334455"
    end
  end

  private
    def home_and_lists(home)
      super + [
        collection(home + "tasks-562738fe71/", "Personal", "VTODO", owner: home),
        collection(home + "cal-89ab12cd34/", "Work", "VEVENT", owner: home)
      ]
    end

    def receive_delete(list, id, call_id: "call_1")
      arguments = { "list" => list, "id" => id }
      payload = invocation_payload(@conversation, tool: "calendar_delete", arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: 7, call_id: call_id, tool: "calendar_delete", arguments: arguments, digest: payload[:digest])
      perform_enqueued_jobs(only: InvocationPreviewJob)
      @conversation.invocations.find_by!(call_id: call_id)
    end
end
