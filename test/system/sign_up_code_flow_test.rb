require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A new person signs up on the card (APP__SIGN_UP_CARD) with a spare number
# bought ahead: the code is texted as the card is signed, she reaches the code
# box on /setup, types it back, and her agent texts hello. Both texts answer
# her own action, so they go at once, at noon in her zone and at 22:00.
# The browser reports America/Toronto, so that is her zone whatever the host's.
# voip.ms is stubbed (VoipmsTestHelper); mail goes to Action Mailer's test deliveries.
class SignUpCodeFlowTest < ApplicationSystemTestCase
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  CELL = "6475550157"
  SPARE = "4165550100"
  ZONE = "America/Toronto"

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    ActionMailer::Base.deliveries.clear
    @texts = stub_voipms
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [] }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/subscriptions/}).to_return(body: { connected: false, version: 1 }.to_json)
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: ZONE)
  end
  teardown do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
    remove_email_settings
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "sign up at noon in her zone: the code is texted, she types it on /setup, and the hello is texted" do
    at_her(12) { walk }
  end

  test "sign up at 22:00 in her zone: the code and the hello are each texted at once" do
    at_her(22) { walk }
  end

  private
    def walk
      card_on do
        PhoneNumberOrder.create!(number: SPARE, state: "spare")
        sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
        assert_selector "h1", text: "Shortest hiring process you’ll ever run."
        wait_for_settled_turbo
        fill_in "sign_up_number", with: "(647) 555-0157"
        fill_in "sign_up_address", with: "12 Main Street"
        check "sign_up_emergency_notice"
        check "sign_up_terms"
        click_on "Sign the offer"

        # The one step to flip if signing goes straight to /setup: `assert_current_path setup_path`.
        go_home_then_follow_the_email_to_setup

        person = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in
        starter = person.starter.reload

        perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
        code = person.approval_phone.reload.code
        assert_equal [ person.approval_phone.code_text ], texts_to_her, "the code was texted to her cell at once"

        assert_selector "h1", text: "#{starter.name} just texted you a code."
        wait_for_settled_turbo
        fill_in "Code", with: code
        click_on "Confirm my cell"
        assert_selector "h1", text: "Check your phone and your email."
        assert person.approval_phone.reload.confirmed?

        # Due now and in the next few seconds, never at the next 08:00.
        2.times { perform_enqueued_jobs(only: WelcomeJob, at: 1.minute.from_now) }
        assert_equal [ "Hi, I'm #{starter.name}, your new assistant. Save this number.", "What should I take off your plate first?" ],
          texts_to_her.drop(1), "the hello was texted at once"
        assert_equal [ SPARE ], @texts.select { it["method"] == "sendSMS" }.map { it["did"] }.uniq, "all from her agent's number"
      end
    end

    # Signing goes home, to her card (SignUpsController); the welcome email links /setup, the code box.
    def go_home_then_follow_the_email_to_setup
      assert_selector ".home-card h2"
      assert_selector ".home__step a[href='#{setup_path}']", text: "Enter the code"
      perform_enqueued_jobs(only: MailDeliveryJob)
      welcome = ActionMailer::Base.deliveries.find { it.subject.end_with?(", your new assistant") }
      assert welcome, "the welcome email was sent"
      link = welcome.body.to_s[%r{https?://\S+/setup\b}]
      assert link, "the welcome email links /setup"
      visit URI(link).path
      assert_current_path setup_path
    end

    def texts_to_her = texts_in(@texts.select { it["dst"] == CELL })

    # The clock at `hour` today in her zone, or tomorrow if that has passed.
    def at_her(hour, &)
      at = ActiveSupport::TimeZone[ZONE].now.change(hour:)
      travel_to(at.past? ? at + 1.day : at, &)
    end

    def card_on(&block)
      with_setting(:app, :sign_up_card, true) do
        with_setting(:voipms, :order, true) do
          with_setting(:voipms, :order_cap, 5) do
            with_setting(:voipms, :order_routing, "account:100001_agents") do
              with_setting(:voipms, :order_pop, "16", &block)
            end
          end
        end
      end
    end
end
