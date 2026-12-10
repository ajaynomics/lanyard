require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# A review finding: a one-off's card ("Do this once, …?") still waited 17
# hours after its time. Past it, the card is missed: Needs you, the bar above
# the box and home's count let it go, and the card says why, in her words.
class MissedOneOffCardTest < ApplicationSystemTestCase
  include AgentTestHelper
  include EmailTestHelper
  include CaldavTestHelper

  PACIFIC = "Pacific Time (US & Canada)"

  setup do
    install_sidecar_settings
    install_email_settings
    install_caldav
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: the person this test signed in
    @agent = @owner.agents.sole
    @agent.update!(name: "Jane", time_zone: PACIFIC, caldav_username: "agent-1", caldav_password: "app-password")
    @agent.workspace.update!(self_serve: true)
    @conversation = create_conversation(@agent)
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/12/wakes}).to_return(body: { rung: true }.to_json)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/12/submissions}).to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "assistant", content: "",
        toolCalls: [ { id: "c1", name: "add_routine" } ] } ], cursor: 1, more: false }.to_json)
    @conversation.sync!
    @at = 2.days.from_now.in_time_zone(PACIFIC).change(hour: 4, min: 57)
    arguments = { "at" => @at.strftime("%Y-%m-%dT%H:%M"), "prompt" => "Remind me to call the vet." }
    payload = invocation_payload(@conversation, tool: "add_routine", arguments: arguments, call_id: "c1")
    Invocation.receive(@conversation.reload, task_id: payload[:taskId], call_id: "c1", tool: "add_routine", arguments: arguments, digest: payload[:digest])
  end

  teardown do
    travel_back
    remove_sidecar_settings
    remove_email_settings
    remove_caldav
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "past its time the one-off's card is missed: gone from the bar, Needs you and home, and it says why" do
    visit conversation_path(@conversation)
    assert_selector "##{dom_id(@conversation, :needs_you)} .needs-you__card", text: "Do this once"

    travel_to(@at + 1.minute)
    Invocation.settle_expired

    visit conversation_path(@conversation)
    assert_no_selector "##{dom_id(@conversation, :needs_you)} .needs-you__card"
    assert_text "This was for #{@at.strftime("%-l:%M %P %a %-d %b")}. That time has passed, so Jane didn’t do it."
    assert_no_text "Waiting for you"

    visit approvals_path
    assert_no_text "Do this once"
    visit root_path
    assert_no_selector ".home-card__waiting"
  end
end
