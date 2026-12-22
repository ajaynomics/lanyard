require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner's card that she allowed and that then failed keeps what
# she approved and says in one line what did not happen and what she can do,
# never showing raw server errors.
class FailedApprovalCardTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.update!(name: "Jane")
    @agent.workspace.update!(self_serve: true)
    @conversation = create_conversation(@agent)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "an email she allowed that then failed keeps its card and uses the email wording" do
    failed = failed_after_approval("c_email", "send_email",
      { "to" => [ "robin@example.test" ], "subject" => "Thursday’s quote", "body" => "Here it is." },
      "SMTP 554 rejected by relay mx.example.test")

    [ conversation_path(@conversation), approval_path(failed) ].each do |path|
      get path
      assert_response :success
      assert_select "##{failed.dom_target} .ui-card__title", text: "Send this email?"
      assert_select "##{failed.dom_target}", text: /robin@example\.test/
      assert_select "##{failed.dom_target}", text: /Thursday’s quote/
      assert_select "##{failed.dom_target} [role=alert]", text: "This email didn’t go out. Ask Jane to send it again."
      assert_select "##{failed.dom_target}", text: /SMTP|554|relay|mx\.example\.test/, count: 0
    end
  end

  test "a text, calendar event, and reminder she allowed that then failed use the wording" do
    [
      [ "c_text", "send_text", { "to" => [ "+15555550199" ], "body" => "On my way." }, "Carrier 503 SMSC unavailable",
        "This text didn’t go out. Ask Jane to send it again." ],
      [ "c_cal", "calendar_save_event", { "list" => "calendar", "title" => "Dentist", "start" => "2026-11-12T15:00" },
        "CalDAV HTTP 412 caldav.example.test", "This event wasn’t saved. Ask Jane to try again." ],
      [ "c_rem", "add_routine", { "at" => "2026-11-12T15:00", "prompt" => "Call the plumber." },
        "The calendar server HTTP 400", "This didn’t go through. Ask Jane to try again." ]
    ].each do |call_id, tool_name, arguments, error, line|
      failed = failed_after_approval(call_id, tool_name, arguments, error)
      get approval_path(failed)
      assert_response :success
      assert_select "##{failed.dom_target} [role=alert]", text: line
      assert_select "##{failed.dom_target}", text: /HTTP|503|412|400|CalDAV|caldav\.example\.test|Carrier|SMSC/, count: 0
    end
  end

  private
    def failed_after_approval(call_id, tool_name, arguments, error)
      entry_id = @conversation.messages.count + 1
      @conversation.messages.create!(entry_key: call_id, entry_id: entry_id, role: "assistant", content: "Working on that.",
        tool_calls: [ { "id" => call_id, "name" => tool_name } ])
      invocation = @conversation.invocations.create!(task_id: "7", call_id: call_id, tool_name: tool_name, digest: call_id,
        arguments: arguments, state: "failed", error: error)
      invocation.create_approval!(decision: "approve", decided_by: @agent.user)
      invocation
    end
end
