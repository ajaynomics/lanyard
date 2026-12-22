require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Real-submit browser proof for SMS consent on /mobile (stubbed voip.ms carrier;
# zero live texts): invalid cell shows a visible error, unticked consent stores
# no text agreement and sends no OPT_IN confirmation, and ticked consent stores
# texts_agreed_at and delivers outgoing MTs matching
# Agent::IncomingText.telnyx_campaign_messages verbatim at both phone (390px)
# and desktop (1280px) widths with zero CSP or SEVERE console errors.
class SmsConsentSubmitTest < ApplicationSystemTestCase
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    @texts = stub_voipms
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [] }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/subscriptions/}).to_return(body: { connected: false, version: 1 }.to_json)
  end

  teardown do
    remove_email_settings
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "at #{width}px, invalid cell shows error, unticked skips OPT_IN, and ticked sends exact compliant MTs" do
      page.current_window.resize_to(width, height)

      with_setting(:app, :name, "Acorn") do
        with_setting(:app, :url, "https://acn.test") do
          with_setting(:app, :support_address, "support@acn.test") do
            # 1. Invalid cell shows a visible error and sends no texts.
            sign_in_via_ajent(subject: "consent-unticked-#{width}", email: "unticked-#{width}@example.test", name: "Unticked")
            user = User.find_by!(oidc_sub: "consent-unticked-#{width}") # tenancy-ok: the signed-in person
            starter = user.starter
            starter.update!(phone_number: "4165550100")

            visit edit_mobile_path
            install_csp_probe
            assert_fits(width)
            fill_in "Your mobile number", with: "12345"
            click_on "Text me a code"
            assert_selector "#flash .flash", text: ApprovalPhone::NOT_A_CELL
            assert_nil user.reload.approval_phone
            assert_empty sent_sms
            assert_no_browser_errors

            # 2. Unticked consent stores nil texts_agreed_at and sends only the confirmation code (no OPT_IN).
            fill_in "Your mobile number", with: "(647) 555-0157"
            assert_unchecked_field "mobile_text_consent"
            click_on "Text me a code"
            assert_selector "label", text: "Code"
            assert_fits(width)

            perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
            phone = user.reload.approval_phone
            assert_nil phone.texts_agreed_at
            code_text = phone.code_text # confirming clears the code (ApprovalPhone#confirm)
            assert_equal [ code_text ], texts_to("6475550157")

            fill_in "Code", with: phone.code
            click_on "Confirm"
            # On to where she was going: signing in someone new keeps root as that (Authentication#start_session_for),
            # and the mobile's code takes her there (MobilesController#onward). Settings is only the fallback.
            assert_current_path root_path
            # Settings' notice for an unticked cell, carried on: she sees the cell took.
            assert_selector "#flash .flash", text: "Got it. (647) 555-0157 is confirmed. Text me from it any time."
            assert phone.reload.confirmed?
            assert_not phone.textable?
            perform_enqueued_jobs(only: WelcomeJob, at: 1.minute.from_now)
            assert_equal [ code_text ], texts_to("6475550157"), "unticked consent never sends OPT_IN"
            assert_no_browser_errors

            # 3. Ticked consent stores texts_agreed_at and sends exact compliant OPT_IN, STOP, START, and HELP MTs.
            sign_in_via_ajent(subject: "consent-ticked-#{width}", email: "ticked-#{width}@example.test", name: "Ticked")
            ticked_user = User.find_by!(oidc_sub: "consent-ticked-#{width}") # tenancy-ok: the signed-in person
            ticked_starter = ticked_user.starter
            ticked_starter.update!(phone_number: "4165550101")
            create_conversation(ticked_starter, durable_id: "13")

            visit edit_mobile_path
            install_csp_probe
            assert_fits(width)
            fill_in "Your mobile number", with: "(647) 555-0158"
            check "mobile_text_consent"
            click_on "Text me a code"
            assert_selector "label", text: "Code"

            perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
            ticked_phone = ticked_user.reload.approval_phone
            assert ticked_phone.texts_agreed_at.present?
            ticked_code_text = ticked_phone.code_text

            fill_in "Code", with: ticked_phone.code
            click_on "Confirm"
            assert_current_path root_path
            assert_selector "#flash .flash", text: "Got it. I’ll text (647) 555-0158 when I need your yes."
            assert ticked_phone.reload.confirmed?
            assert ticked_phone.textable?
            assert_no_browser_errors

            perform_enqueued_jobs(only: WelcomeJob, at: 1.minute.from_now)
            expected = Agent::IncomingText.telnyx_campaign_messages
            assert_equal [ ticked_code_text, expected[:welcome_opt_in] ], texts_to("6475550158")

            TextReceiveJob.perform_now("kw-stop-#{width}", from: "6475550158", to: "4165550101", body: "STOP", at: Time.current)
            TextReceiveJob.perform_now("kw-start-#{width}", from: "6475550158", to: "4165550101", body: "START", at: Time.current)
            TextReceiveJob.perform_now("kw-help-#{width}", from: "6475550158", to: "4165550101", body: "HELP", at: Time.current)

            assert_equal [ expected[:optout_message], expected[:optin_message], expected[:help_message] ],
              texts_to("6475550158").last(3)
          end
        end
      end
    end
  end

  private
    def sent_sms = @texts.select { it["method"] == "sendSMS" }
    def texts_to(cell) = texts_in(@texts.select { it["dst"] == cell })

    def assert_fits(width)
      assert_operator page.evaluate_script("document.documentElement.scrollWidth"), :<=, width,
        "the page scrolls sideways at #{width}px"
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
