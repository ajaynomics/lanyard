require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Signing up is one short screen: her name, your cell, the boxes and Continue. What has a good answer already (the
# username) or may wait (the business) is folded, there for whoever wants it. A refusal is said beside its field, in
# the card's own words, with the field ready to type in; and every bit of it works from the keyboard.
class SignUpOneScreenTest < ApplicationSystemTestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  APP = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 " \
        "Hotwire Native iOS; Turbo Native iOS; bridge-components: []"

  setup do
    install_sidecar_settings
    install_voipms_settings
    stub_voipms
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
    page.current_window.resize_to(1400, 1400)
  end

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "at #{width}, two fields and the boxes sign her up, with nothing else asked and nothing wider than the screen" do
      page.current_window.resize_to(width, height)
      on_the_card do
        assert_equal %w[ sign_up_agent_name sign_up_number ], typed_in
        assert_selector "details:not([open]) > summary", text: "Tell her about your business (optional)"
        assert_selector "details:not([open]) > summary", text: "Your username"
        assert_equal 0, evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth"), "no sideways scroll"

        fill_in "Your cell", with: "(604) 555-0199"
        agree
        click_on "Continue"
        assert_current_path setup_path
        assert_equal "marcoexample", person.username
        assert_equal "6045550199", person.approval_phone.number
      end
    end
  end

  test "the first email she sends says her name as it is typed" do
    on_the_card do
      fill_in "What should we call her?", with: "Robin"
      assert_selector ".offer__email", text: "I’m Robin, your new assistant"
    end
  end

  test "a missing cell is said under the cell, in the card's words, with the cell ready to type in, until it is there" do
    on_the_card do
      agree
      click_on "Continue"
      assert_selector "#sign_up_number_error", exact_text: "Enter your cell number."
      assert_equal "sign_up_number", evaluate_script("document.activeElement.id")
      assert_selector "#sign_up_number[aria-invalid=true]"

      send_keys "6045550199"
      assert_no_selector "#sign_up_number_error"
      assert_no_selector "#sign_up_number[aria-invalid=true]"
    end
  end

  test "unticked boxes each say so, and the first is the one focused" do
    on_the_card do
      fill_in "Your cell", with: "(604) 555-0199"
      click_on "Continue"
      assert_selector "#sign_up_emergency_notice_error", exact_text: "Tick both boxes to continue."
      assert_selector "#sign_up_terms_error", exact_text: "Tick both boxes to continue."
      assert_equal "sign_up_emergency_notice", evaluate_script("document.activeElement.id")
    end
  end

  test "at 390, a username another has comes back open, focused and on the screen, and everything else as it was" do
    page.current_window.resize_to(390, 844)
    User.create!(oidc_sub: "robin-old", email: "robin@example.com", username: "taken") # tenancy-ok: another person, install-wide
    on_the_card do
      find("summary", text: "Your username").click
      fill_in "Your username", with: "taken"
      fill_in "Your cell", with: "(604) 555-0199"
      agree
      click_on "Continue"

      assert_selector "#sign_up_username_error", exact_text: "@taken is taken"
      assert_equal "sign_up_username", evaluate_script("document.activeElement.id")
      top, bottom = evaluate_script("(r => [ r.top, r.bottom ])(document.getElementById('sign_up_username').getBoundingClientRect())")
      assert_operator top, :>=, evaluate_script("document.querySelector('.app-header').getBoundingClientRect().bottom")
      assert_operator bottom, :<=, 844
      assert_field "Your cell", with: "(604) 555-0199"
      assert_checked_field "sign_up_terms"
    end
  end

  test "an emptied username is asked for even while it is folded away" do
    on_the_card do
      find("summary", text: "Your username").click
      fill_in "Your username", with: ""
      find("summary", text: "Your username").click
      fill_in "Your cell", with: "(604) 555-0199"
      agree
      click_on "Continue"
      assert_selector "details[open] #sign_up_username_error", exact_text: "Pick a username."
      assert_equal "sign_up_username", evaluate_script("document.activeElement.id")
    end
  end

  test "from the keyboard alone, the business is unfolded and told, and goes on her" do
    on_the_card do
      find("summary", text: "Tell her about your business").send_keys(:enter)
      fill_in "Business name", with: "Marco Renovations"
      find("label", text: "Chasing quotes").find("input", visible: :all).send_keys(:space)
      find_field("Your cell").send_keys("6045550199", :enter)
      assert_selector "#sign_up_terms_error", exact_text: "Tick both boxes to continue."
      find("#sign_up_emergency_notice").send_keys(:space)
      find("#sign_up_terms").send_keys(:space, :enter)
      assert_current_path setup_path
      assert_equal({ "business_name" => "Marco Renovations", "take_first" => [ "Chasing quotes" ] }, person.starter.intake)
    end
  end

  # The phone app draws no header of the web's, and Settings sends her back here, so the page's own is her only way out.
  test "in the phone app, whoever is signed in is named on the card, and can sign out there" do
    # Its web view has no service worker, whose own fetches would carry the browser's name (ApplicationSystemTestCase#apply_device_emulation).
    page.driver.browser.execute_cdp("Network.enable")
    page.driver.browser.execute_cdp("Network.setBypassServiceWorker", bypass: true)
    page.driver.browser.execute_cdp("Network.setUserAgentOverride", userAgent: APP)
    with_setting(:app, :sign_up_card, true) do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
      visit edit_sign_up_path
      assert_selector "html[data-native-app]", visible: :all
      assert_selector "#sign_up_as", text: "Marco Example, marco@example.com"
      click_on "Sign out"
      wait_until("her session to end") { person.sessions.none? }
    end
  ensure
    page.driver.browser.execute_cdp("Network.setUserAgentOverride", userAgent: "")
    page.driver.browser.execute_cdp("Network.setBypassServiceWorker", bypass: false)
  end

  private
    def on_the_card
      with_setting(:app, :sign_up_card, true) do
        sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example", ordinary: false)
        assert_field "What should we call her?"
        wait_for_settled_turbo
        yield
      end
    end

    def agree
      check "sign_up_emergency_notice"
      check "sign_up_terms"
    end

    def person = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in

    # The ids of the boxes on the screen a person types in.
    def typed_in = all("main input:not([type=checkbox], [type=radio], [type=submit], [type=hidden]), main textarea").map { it[:id] }
end
