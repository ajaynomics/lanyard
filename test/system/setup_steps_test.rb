require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# On one long page a new person ended up scrolling below the setup, so it is steps.
# As she sees it: her cell's code, then one setup page, and every way out of it is her assistant's chat.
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

  test "at 390, her cell, then the setup page, then Robin's chat" do
    walk(390, 844)
  end

  test "at 1280, her cell, then the setup page, then Robin's chat" do
    walk(1280, 800)
  end

  [ [ 390, 844 ], [ 1280, 800 ] ].each do |width, height|
    test "at #{width}, /setup has one way on, on the first screen, and it opens Robin's chat" do
      page.current_window.resize_to(width, height)
      @user.approval_phone.update_columns(confirmed_at: Time.current)
      visit setup_path
      assert_selector ".offer__badge", text: "Robin"
      assert_selector ".offer__badge", text: "(416) 555-0100"
      assert_selector "main a[href='#{conversation_page_path(@agent.conversation)}']", count: 1
      assert_selector "#setup_connections ~ .offer__onward" # what she may connect first, then the way on
      way_on = find_link("Start chatting with Robin", exact: true)
      assert_operator way_on.rect.y + way_on.rect.height, :<=, height, "no scrolling to go on"

      way_on.click
      assert_chat_with @agent
    end

    test "at #{width}, an offer on /setup reads as its name with its button beside it, then what it is for" do
      page.current_window.resize_to(width, height)
      @user.approval_phone.update_columns(confirmed_at: Time.current)
      visit setup_path
      within "#setup_google" do
        name, button, words = find("h3").rect, find_button("Connect Google").rect, find("p", text: "Connect Gmail, Google Calendar").rect
        assert_operator button.x, :>=, name.x + name.width, "the button is beside the name"
        assert_in_delta name.y + name.height / 2, button.y + button.height / 2, 2, "on the same line"
        assert_operator words.y, :>=, button.y + button.height, "and the words under both"
      end
    end

    test "at #{width}, what to do when no email came is one tap away" do
      page.current_window.resize_to(width, height)
      @user.approval_phone.update_columns(confirmed_at: Time.current)
      visit setup_path
      assert_no_text "Check your spam folder."
      find("summary", text: "just sent you an email. Not there?").send_keys(:enter)
      assert_text "Nothing yet? Check your spam folder."
      assert_text "Still nothing? Write to"
    end

    test "at #{width}, starting another assistant opens its chat, not Robin's" do
      page.current_window.resize_to(width, height)
      visit new_agent_path
      fill_in "Name", with: "Ledger"
      click_on "Start"

      assert_selector ".chat__title", text: "Ledger"
      assert_chat_with @user.agents.find_by!(name: "Ledger")
    end
  end

  # 10DLC filing evidence (04:3xZ 16 Dec): ticked, /setup shows the one confirmation she texted, at 390.
  test "at 390, a ticked cell's step 2 shows the confirmation she texted, as it looks on the phone" do
    @user.approval_phone.update!(texts_agreed_at: Time.current)
    page.current_window.resize_to(390, 844)
    visit setup_path
    fill_in "Code", with: "482913"
    click_on "Confirm my cell"
    assert_selector "h1", text: /\ASay hello to /
    assert_selector ".setup__texts-label", exact_text: "Robin also texted you this:"
    assert_selector ".setup__bubble", count: 1, exact_text: Agent::IncomingText.fill(Agent::Welcome::OPT_IN)
    assert_equal 0, page.evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth"), "no sideways scroll"
    save_screenshot(Rails.root.join("tmp/screenshots/setup-texted-ticked-390.png"))
  end

  # Headed, the code screen can be skipped for now; her agent texts once her cell is confirmed.
  test "at 390, headed, the code screen's Skip for now goes to the setup page" do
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
    assert_current_path setup_path(skip_code: 1)
    assert_selector "h1", text: /\ASay hello to /
    assert_button "Connect Google"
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
      assert_no_text "Step 1 of 3"
      shot(width, 1)

      fill_in "Code", with: "482913"
      click_on "Confirm my cell"
      assert_selector "h1", text: /\ASay hello to /
      assert_no_text "Step 2 of 3"
      assert_button "Connect Google" # one press to Google (#1451)
      assert_equal 0, page.evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth"), "no sideways scroll"
      shot(width, 2)

      click_on "Start chatting with Robin"
      assert_chat_with @agent
    end

    def assert_chat_with(agent)
      assert_selector "#composer"
      assert_selector ".chat__title", text: agent.name
      assert_current_path conversation_page_path(agent.conversation)
    end

    def shot(width, step) = save_screenshot(Rails.root.join("tmp/screenshots/setup-step-#{step}-#{width}.png"))
end
