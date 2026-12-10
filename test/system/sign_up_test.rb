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
      fill_in "sign_up_address", with: "12 Main Street"
      check "sign_up_emergency_notice"
      check "sign_up_terms"
      click_on "Sign the offer"
      assert_selector ".home-card h2"
      visit "/setup"
      assert_selector "h1", text: "#{User.find_by!(oidc_sub: "77").starter.name} is getting her phone number." # tenancy-ok: the test reads the person it signed in

      person = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in
      perform_enqueued_jobs(except: PhoneNumberOrderJob) { person.starter.take_ordered_number("4165550123") }
      assert_equal [ person.approval_phone.reload.code_text ], texts_in(@texts), "the number landing texts the code from it"

      assert_selector "h1", text: "#{person.starter.name} just texted you a code."
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
      code = person.approval_phone.reload.code
      assert_equal [ person.approval_phone.code_text ], texts_in(@texts)
      wait_for_settled_turbo
      fill_in "Code", with: code
      click_on "Confirm my cell"

      assert_selector "h1", text: "Check your phone and your email."
      assert person.approval_phone.reload.confirmed?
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

  test "sign up with a street address: home shows her card, and her agent's zone is the address's" do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "America/Toronto")
    zone = zone_after_signing("(647) 555-0157", address: "100 Granville St, Vancouver BC V6C 1T2") do |starter|
      assert_selector ".home-card h2", text: starter.name
      assert_text "Signed. Check your email for what comes next."
      assert_no_selector "h1", text: "is getting her phone number."
    end
    assert_equal "Pacific Time (Canada)", zone
  ensure
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
  end

  test "sign up with a street address at 390: Settings, You shows it in its field, and a new one saved there stays" do
    page.current_window.resize_to(390, 844)
    card_on do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
      assert_selector "h1", text: "Shortest hiring process you’ll ever run."
      wait_for_settled_turbo

      fill_in "sign_up_number", with: "(604) 555-0199"
      fill_in "sign_up_address", with: "12 Main St, Toronto ON M5V 3L9"
      check "sign_up_emergency_notice"
      check "sign_up_terms"
      click_on "Sign the offer"
      assert_selector ".home-card h2"

      visit settings_account_path
      within("#user_address_form") do
        assert_field "Your street address", with: "12 Main St, Toronto ON M5V 3L9"
        fill_in "Your street address", with: "100 Granville St, Vancouver BC V6C 1T2"
        click_on "Save"
      end
      assert_text "Saved. Your time zone is now Pacific time."
      assert_field "Your street address", with: "100 Granville St, Vancouver BC V6C 1T2"

      visit settings_account_path
      assert_field "Your street address", with: "100 Granville St, Vancouver BC V6C 1T2"
      assert_equal "100 Granville St, Vancouver BC V6C 1T2", User.find_by!(oidc_sub: "77").address # tenancy-ok: the test reads the person it signed in
    end
  end

  test "sign up at 390 wide: a cell that isn't one says so once, under the field, and the field keeps the number" do
    page.current_window.resize_to(390, 844)

    card_on do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
      assert_selector "h1", text: "Shortest hiring process you’ll ever run."
      wait_for_settled_turbo

      fill_in "sign_up_number", with: "647555"
      fill_in "sign_up_address", with: "12 Main Street"
      check "sign_up_emergency_notice"
      check "sign_up_terms"
      click_on "Sign the offer"

      assert_text "Use a 10-digit Canadian or US cell number.", count: 1
      assert_no_selector ".handle__field .field__error"
      assert_selector ".handle__field + #sign_up_number_error", text: "Use a 10-digit Canadian or US cell number."
      assert_equal "647555", find_field("sign_up_number").value
      box = page.evaluate_script("document.getElementById('sign_up_number').closest('.handle__field').getBoundingClientRect().bottom")
      error = page.evaluate_script("document.getElementById('sign_up_number_error').getBoundingClientRect().top")
      assert_operator error, :>=, box, "the error sits below the field's box"
    end
  end

  private
    # Signs the card with `number` and `address`, sees home (yielding her starter, for what it shows), then opens her
    # starter's page: the zone its Her time zone field holds.
    # Her browser's zone goes with the card unless `browser_zone` is false.
    def zone_after_signing(number, browser_zone: true, address: "12 Main Street")
      install_email_settings
      card_on do
        sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
        assert_selector "h1", text: "Shortest hiring process you’ll ever run."
        wait_for_settled_turbo
        zone = find("input[name=time_zone]", visible: :all)
        assert_equal "America/Toronto", zone.value, "the browser filled in its zone" if browser_zone
        page.execute_script("document.querySelector('input[name=time_zone]').value = ''") unless browser_zone

        fill_in "sign_up_number", with: number
        fill_in "sign_up_address", with: address
        check "sign_up_emergency_notice"
        check "sign_up_terms"
        click_on "Sign the offer"
        assert_selector ".home-card h2"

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
