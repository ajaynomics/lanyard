require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Found on a live install: a self-serve owner sees no Tools page,
# no iMessage or Concourse switches, and on Channels her number, her email
# and Add to your phone, at a phone's width and a laptop's.
class SelfServeOwnerSettingsSystemTest < ApplicationSystemTestCase
  include AgentTestHelper
  include EmailTestHelper
  include VoipmsTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    install_voipms_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @agent.update!(phone_number: "6475550123")
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true)
    @agent.user.update!(username: "owner")
    @conversation = create_conversation(@agent)
  end

  teardown do
    remove_voipms_settings
    remove_email_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner sees no Tools, no iMessage or Concourse switches, and her number, email and Add to your phone on Channels" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)

      # No Tools in her settings' sections. The page itself is a 404, which
      # SelfServeOwnerSettingsTest asserts: here it would be the debug page.
      visit agent_path(@agent)
      assert_selector "h1"
      assert_no_link "Tools"

      visit conversation_path(@conversation)
      assert_no_selector "#connectors_button", visible: :all

      visit workspace_path(@workspace)
      assert_no_selector "#tool_switches", visible: :all, wait: 0
      assert_no_text "Ask before every iMessage"
      assert_no_text "Ask before every Concourse send"

      visit agent_channels_path(@agent)
      assert_selector "h1", text: "How to reach her"
      # The titles are uppercased by CSS, and the browser's text is what it shows.
      assert_equal [ "email", "phone", "add to your phone" ], all(".ui-group__title").map { it.text.downcase }
      assert_selector "#phone_calendar h2", text: /\Aadd to your phone\z/i
      assert_selector "#phone_number", text: "(647) 555-0123"
      assert_no_text "not available in self-serve workspaces"
      assert_no_text "given by the install"
    end
  end

  # The approved words for You and Notifications at a phone's width: her assistant's name from the record, Your cell once,
  # and no quiet hours.
  test "a self-serve owner's You and Notifications pages say her assistant's name and Your cell once, at 390" do
    @agent.update!(name: "Jane")
    user = @agent.user
    ApprovalPhone.create!(user: user, agent: @agent, number: "6045550199", confirmed_at: Time.current)
    page.current_window.resize_to(390, 844)

    visit settings_account_path
    assert_selector "#user_name_help", exact_text: "The name Jane uses for you. Your email comes from your #{DurableAssistants::Oidc.label} account; change it there."
    assert_no_selector "#user_address_help"
    assert_selector "#approval_phone .ui-group__help",
      exact_text: "Text Jane from this number any time. She checks with you before she sends or shares anything you didn’t ask for, unless you told her “Always” for that person. Payments always need your yes. Sign-ins need it too, unless you chose “Always allow” for that site."
    assert_selector "#approval_phone .ui-row__label", exact_text: "Your cell"
    assert_equal 1, find("#approval_phone").text.scan(/your cell/i).size, "Your cell once"

    visit settings_notifications_path
    assert_selector "h1", text: "Notifications"
    assert_not page.has_text?("Between 9 pm and 8 am", wait: 0), "no quiet hours"
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  # Rechecked on a live install: Jane's page, opened from her card on home, at a phone's width and a
  # laptop's: her drawing, cream ground with rows on paper, the way back to Your office, the quiet-phone line, no
  # signature switch, and her address's domain and Change on one line under the field.
  test "a self-serve owner's assistant page, from home, wears the paperwork and goes back to Your office" do
    @agent.update!(name: "Jane")
    with_setting(:app, :paperwork_look, true) do
      [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
        page.current_window.resize_to(width, height)
        visit root_path
        within("#home_agent_#{@agent.id}") { click_link "Jane" }
        assert_field "agent[name]", with: "Jane"

        assert_selector ".settings__header img[src='/brand/jane-avatar.svg']"
        assert_no_selector ".settings__header .ui-avatar"
        assert_selector "#agent_notifications", text: "A card waiting on you makes a sound and comes through even when your phone is set to quiet."
        assert_no_selector "#agent_signature"
        assert_no_text "to her email signature"

        style = ->(selector, property) { page.evaluate_script("getComputedStyle(document.querySelector(#{selector.to_json})).#{property}") }
        assert_equal "rgb(250, 246, 238)", style.("body", "backgroundColor"), "cream ground at #{width}"
        assert_equal "rgb(255, 253, 248)", style.("#agent_identity .ui-group__rows", "backgroundColor"), "rows on paper at #{width}"
        assert_equal "rgb(228, 221, 207)", style.("#agent_identity .ui-group__rows > li + li", "borderTopColor"), "lines at #{width}"

        if width == 390
          field, domain, change = [ "#agent_email_name", "#agent_email_address .agent-email__change > span", "#agent_email_address .agent-email__change button" ].map do |selector|
            page.evaluate_script("document.querySelector(#{selector.to_json}).getBoundingClientRect().toJSON()")
          end
          assert_operator domain["top"], :>=, field["bottom"], "the domain goes under the field"
          assert_in_delta domain["top"] + domain["height"] / 2, change["top"] + change["height"] / 2, 2, "the domain and Change share a line"
        end

        if width == 390
          find("a.settings__up", text: "Settings").click
          assert_current_path settings_path
          visit root_path
        else
          within(".settings__nav") { click_link "‹ Your office" }
        end
        assert_current_path root_path
      end
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
