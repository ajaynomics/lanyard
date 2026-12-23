require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A new person in a real browser: sign-in lands on the card (NH-1), signing it
# goes home to her card, and the setup page the welcome email links (/setup)
# waits for her number, its code is typed back, and the offer page follows.
# voip.ms is stubbed (VoipmsTestHelper); the number order's job is left
# queued and the number given as it lands (Agent#take_ordered_number);
# /setup, looking again, texts the code.
class SignUpTest < ApplicationSystemTestCase
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    @texts = stub_voipms
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "sign up: the card, the wait for her number, the code, then the offer page" do
    card_on do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
      assert_selector "h1", text: "Shortest hiring process you’ll ever run."
      wait_for_settled_turbo

      fill_in "sign_up_number", with: "(604) 555-0199"
      check "sign_up_emergency_notice"
      check "sign_up_terms"
      click_on "Continue"
      assert_current_path setup_path
      assert_text "#{User.find_by!(oidc_sub: "77").starter.name} is getting her phone number." # tenancy-ok: the test reads the person it signed in

      person = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in
      perform_enqueued_jobs(except: PhoneNumberOrderJob) { person.starter.take_ordered_number("4165550123") }
      assert_equal [ person.approval_phone.reload.code_text ], texts_in(@texts), "the number landing texts the code from it"

      visit "/setup"
      assert_title "#{person.starter.name} just texted you a code."
      assert_selector "h1", text: "#{person.starter.name} just texted you a code."
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
      code = person.approval_phone.reload.code
      assert_equal [ person.approval_phone.code_text ], texts_in(@texts)
      wait_for_settled_turbo
      fill_in "Code", with: code
      click_on "Confirm my cell"

      assert_selector "h1", text: /\ASay hello to /
      assert person.approval_phone.reload.confirmed?
    end
  end

  # Someone's assistant has no business of their own to name.
  test "sign up as a PA: the Terms box says for work, a business, a job or as a PA; with no business named, signing makes the account" do
    card_on do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
      wait_for_settled_turbo

      find("summary", text: "Tell her about your business (optional)").click
      assert_equal "", find_field("Business name").value
      assert_no_checked_field "sign_up[business_kind]"
      fill_in "sign_up_number", with: "(604) 555-0199"
      check "sign_up_emergency_notice"
      check "I agree to them and to the Privacy Policy, and I’m using Durable Assistants for work (a business, my job, or as a PA)."
      click_on "Continue"

      assert_current_path setup_path
      person = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in
      assert person.username.present?
      assert person.terms_accepted_at.present?
      assert_equal "en", person.terms_locale
      assert_equal({}, person.starter.intake.to_h)
    end
  end

  test "sign up: the browser's America/Toronto is saved as her agent's zone and shown on her page" do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "America/Toronto")
    assert_equal "Eastern Time (US & Canada)", zone_after_signing("(604) 555-0199")
  ensure
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
  end

  test "sign up: with no zone from the browser, a 647 cell saves Eastern time as her agent's zone, shown on her page" do
    assert_equal "Eastern Time (US & Canada)", zone_after_signing("(647) 555-0157", browser_zone: false)
  end

  test "sign up at 390: the card asks for no street address; signed, home shows her card, her zone the browser's" do
    page.current_window.resize_to(390, 844)
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "America/Toronto")
    zone = zone_after_signing("(604) 555-0199") do |starter|
      assert_current_path setup_path
    end
    assert_equal "Eastern Time (US & Canada)", zone

    visit settings_account_path
    assert_no_text "street address"
    assert_no_field "Your street address"
  ensure
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
  end

  test "sign up at 390 wide: a cell that isn't one says so once, under the field, and the field keeps the number" do
    page.current_window.resize_to(390, 844)

    card_on do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
      assert_selector "h1", text: "Shortest hiring process you’ll ever run."
      wait_for_settled_turbo

      fill_in "sign_up_number", with: "647555"
      check "sign_up_emergency_notice"
      check "sign_up_terms"
      click_on "Continue"

      assert_text "Use a 10-digit Canadian or US cell number.", count: 1
      assert_selector "#sign_up_number + #sign_up_number_error", text: "Use a 10-digit Canadian or US cell number."
      assert_equal "647555", find_field("sign_up_number").value
      box = page.evaluate_script("document.getElementById('sign_up_number').getBoundingClientRect().bottom")
      error = page.evaluate_script("document.getElementById('sign_up_number_error').getBoundingClientRect().top")
      assert_operator error, :>=, box, "the error sits below the field's box"
    end
  end

  private
    # Signs the card with `number`, sees home (yielding her starter, for what it shows), then opens her
    # starter's page: the zone its Her time zone field holds.
    # Her browser's zone goes with the card unless `browser_zone` is false.
    def zone_after_signing(number, browser_zone: true)
      install_email_settings
      card_on do
        sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
        assert_selector "h1", text: "Shortest hiring process you’ll ever run."
        assert_no_field "sign_up_address"
        assert_selector "label[for=sign_up_number]", exact_text: "Your cell"
        wait_for_settled_turbo
        zone = find("input[name=time_zone]", visible: :all)
        assert_equal "America/Toronto", zone.value, "the browser filled in its zone" if browser_zone
        page.execute_script("document.querySelector('input[name=time_zone]').value = ''") unless browser_zone

        fill_in "sign_up_number", with: number
        check "sign_up_emergency_notice"
        check "sign_up_terms"
        click_on "Continue"
        assert_current_path setup_path

        starter = User.find_by!(oidc_sub: "77").starter # tenancy-ok: the test reads the person it signed in
        yield starter if block_given?
        visit agent_page_path(starter)
        find_field("Her time zone").value
      end
    ensure
      remove_email_settings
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
