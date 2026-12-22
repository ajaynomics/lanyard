require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# On one long page a new person ended up scrolling below the setup, so it is steps.
# As she sees it: step 1 of 3, then each next step once the one before is done, then home.
class SetupStepsSystemTest < ApplicationSystemTestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  CELL = "6475550157"
  NUMBER = "4165550100"

  setup do
    install_sidecar_settings
    install_voipms_settings
    stub_voipms
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [] }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/subscriptions/}).to_return(body: { connected: false, version: 1 }.to_json)
    @apps = Rails.application.config.x.connectors[:apps]
    Rails.application.config.x.connectors[:apps] = { google: { client_id: "install-client", client_secret: "synthetic-install-secret" } }
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @user.starter
    @agent.update_columns(name: "Robin", phone_number: NUMBER)
    @agent.workspace.update!(self_serve: true)
    ApprovalPhone.create!(user: @user, agent: @agent, number: CELL, code: "482913", code_sent_at: Time.current, attempts: 0)
  end

  teardown do
    Rails.application.config.x.connectors[:apps] = @apps
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "at 390, her cell, then Robin, then Gmail, one page each, then home" do
    walk(390, 844)
  end

  test "at 1280, her cell, then Robin, then Gmail, one page each, then home" do
    walk(1280, 800)
  end

  # 10DLC filing evidence (04:3xZ 16 Dec): ticked, /setup shows the one confirmation she texted, at 390.
  test "at 390, a ticked cell's step 2 shows the confirmation she texted, as it looks on the phone" do
    @user.approval_phone.update!(texts_agreed_at: Time.current)
    page.current_window.resize_to(390, 844)
    visit setup_path
    fill_in "Code", with: "482913"
    click_on "Confirm my cell"
    assert_selector "h1", text: "Check your email."
    assert_selector ".setup__texts-label", exact_text: "Robin also texted you this:"
    assert_selector ".setup__bubble", count: 1, exact_text: Agent::IncomingText.fill(Agent::Welcome::OPT_IN)
    assert_equal 0, page.evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth"), "no sideways scroll"
    save_screenshot(Rails.root.join("tmp/screenshots/setup-texted-ticked-390.png"))
  end

  # Headed, the code screen can be skipped for now; her agent texts once her cell is confirmed.
  test "at 390, headed, the code screen's Skip for now goes home, to Robin's card and the code still to type" do
    page.current_window.resize_to(390, 844)
    visit setup_path
    assert_selector "h1", text: "Robin just texted you a code."
    assert_link "Skip for now"
    assert_selector "p", exact_text: "Texts from Robin start once your cell is confirmed."
    assert_equal 0, page.evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth"), "no sideways scroll"
    # The whole page, Skip for now and the line under it too: Chrome takes no full-page shot (Selenium's full_page is
    # Firefox's), so the window is made as tall as the page, still 390 wide.
    page.current_window.resize_to(390, [ 844, page.evaluate_script("document.documentElement.scrollHeight") + 200 ].max)
    assert page.evaluate_script("document.documentElement.scrollHeight <= window.innerHeight"), "the window holds the whole page"
    save_screenshot(Rails.root.join("tmp/screenshots/setup-code-skip-390.png"))

    click_on "Skip for now"
    assert_current_path root_path
    assert_selector "#home_agent_#{@agent.id}"
    assert_selector ".home__step", text: "One step left: type the code Robin texted to"
    assert_link "Enter the code", href: setup_path
  end

  test "at 390, headless, the code screen has no way past it" do
    with_setting(:app, :delivery, "headless") do
      page.current_window.resize_to(390, 844)
      visit setup_path
      assert_selector "h1", text: "Robin just texted you a code."
      assert_no_link "Skip for now"
      assert_no_text "start once your cell is confirmed"
    end
  end

  private
    def walk(width, height)
      page.current_window.resize_to(width, height)
      visit setup_path
      assert_selector "h1", text: "Robin just texted you a code."
      assert_text "Step 1 of 3"
      assert_step_list current: "Confirm your cell", done: []
      shot(width, 1)

      fill_in "Code", with: "482913"
      click_on "Confirm my cell"
      assert_selector "h1", text: "Check your email."
      assert_text "Step 2 of 3"
      assert_step_list current: "Meet Robin", done: [ "Confirm your cell" ]
      assert_no_link "Connect Gmail"
      shot(width, 2)

      click_on "Next"
      assert_selector "h1", text: "Connect your Gmail."
      assert_text "Step 3 of 3"
      assert_step_list current: "Connect Gmail (optional)", done: [ "Confirm your cell", "Meet Robin" ]
      assert_button "Connect Gmail" # one press to Google (#1451)
      assert_equal 0, page.evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth"), "no sideways scroll"
      shot(width, 3)

      click_on "Skip for now"
      assert_current_path root_path
      assert_no_text "Step 3 of 3"
    end

    def assert_step_list(current:, done:)
      within ".setup__steps" do
        assert_selector "li[aria-current='step']", text: current, count: 1
        assert_equal done, all("li[data-done]").map(&:text).map(&:squish)
      end
    end

    def shot(width, step) = save_screenshot(Rails.root.join("tmp/screenshots/setup-step-#{step}-#{width}.png"))
end
