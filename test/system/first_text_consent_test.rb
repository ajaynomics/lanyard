require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Real browser verification for the first-text
# verbal consent checkbox on the send_text approval card: submitting unchecked
# shows a visible error and sends nothing; checking verbal consent approves,
# records verbal_consent_at, and sends her Brand+STOP+HELP opener followed by
# the approved text (stubbed carrier only — zero live texts).
class FirstTextConsentTest < ApplicationSystemTestCase
  include AgentTestHelper
  include VoipmsTestHelper
  include ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    @forms = stub_voipms
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @owner.agents.sole
    @agent.update!(phone_number: "+1 (647) 555-0123")
    @conversation = create_conversation(@agent)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [], queued: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/12/(submissions|wakes)}).to_return(body: { rung: true }.to_json)
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "at #{width}px submitting a first-text approval unchecked refuses loudly and checking verbal consent sends Brand+STOP+HELP first" do
      page.current_window.resize_to(width, height)
      args = { "to" => "2895550188", "body" => "Your parcel is here." }
      invocation = receive_send_text(args, call_id: "first-#{width}")

      visit approval_path(invocation)
      install_csp_probe

      assert_selector "input[type='checkbox'][name='verbal_consent']:not(:checked)"
      assert_text "They verbally agreed to receive texts from #{@agent.name}"

      # Unchecked submit fails loudly to the owner and sends nothing.
      click_button "Allow once"
      assert_text Agent::FirstTextConsent::APPROVAL_ERROR
      assert invocation.reload.awaiting_person?
      assert_empty @forms
      assert_no_browser_errors

      # Checking verbal consent approves, persists verbal_consent_at, and sends Brand+STOP+HELP confirmation first.
      check "They verbally agreed to receive texts from #{@agent.name}"
      click_button "Allow once"
      assert_text "Allowed."
      assert_equal "approved", invocation.reload.state
      assert invocation.approval.verbal_consent_at.present?
      assert_no_browser_errors

      receive_send_text(args, call_id: "first-#{width}")
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_equal "succeeded", invocation.reload.state

      # Test Operator's opener on this install is past one SMS, so it goes with her words as one text, opener first.
      opener = Agent::FirstTextConsent.confirmation_text(@agent)
      assert_not DurableAssistants::Voipms.sms?(opener), opener
      sent = @forms.map { it["message"] }
      assert_equal [ "#{opener}\n\nYour parcel is here." ], sent
      assert_includes sent.first, DurableAssistants.config(:app, :name)
      assert_includes sent.first, "Msg frequency varies."
      assert_includes sent.first, "Msg & data rates may apply."
      assert_includes sent.first, "STOP"
      assert_includes sent.first, "HELP"
    end
  end

  private
    def receive_send_text(arguments, call_id:)
      payload = invocation_payload(@conversation, tool: "send_text", arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation.reload, task_id: payload[:taskId], call_id: call_id, tool: "send_text",
        arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: call_id)
    end

    def install_csp_probe
      page.execute_script(<<~JS)
        window.__cspViolations = window.__cspViolations || []
        if (!window.__cspProbeInstalled) {
          window.__cspProbeInstalled = true
          document.addEventListener("securitypolicyviolation", e => window.__cspViolations.push(`${e.violatedDirective}: ${e.blockedURI}`))
        }
      JS
    end

    def assert_no_browser_errors
      csp = page.evaluate_script("window.__cspViolations || []")
      assert_empty csp, "CSP violations: #{csp.inspect}"
      severe = page.driver.browser.logs.get(:browser).select { it.level == "SEVERE" }.map(&:message)
      assert_empty severe, "browser console errors: #{severe.inspect}"
    end
end
