require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A walk-through: a card waiting on the person shows on her home card
# as "1 waiting for your yes", a tap from Needs you, where they answer it.
# With nothing waiting, no line. At a phone's width and a laptop's.
class HomeWaitingTest < ApplicationSystemTestCase
  include AgentTestHelper
  include ActionView::RecordIdentifier

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @conversation = @agent.conversation || create_conversation(@agent)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner's home card says 1 thing waiting for your yes and opens Needs you" do
    @agent.workspace.update!(self_serve: true)
    @conversation.invocations.create!(task_id: "7", call_id: "toolu_tea", tool_name: "ask_person",
      arguments: { "question" => "Tea?" }, digest: "tea", state: "awaiting_person", expires_at: 1.day.from_now)
    page.current_window.resize_to(390, 844)
    visit root_path
    within("##{dom_id(@agent, :home)}") { click_link "1 thing waiting for your yes" }
    assert_current_path approvals_path
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "her home card says 1 waiting for your yes and opens Needs you; answered, the line goes, at #{width}" do
      page.current_window.resize_to(width, height)
      visit root_path
      within("##{dom_id(@agent, :home)}") { assert_no_text "waiting for your yes" }

      card = @conversation.invocations.create!(task_id: "7", call_id: "toolu_tea", tool_name: "ask_person",
        arguments: { "question" => "Tea?" }, digest: "tea", state: "awaiting_person", expires_at: 1.day.from_now)
      visit root_path
      within("##{dom_id(@agent, :home)}") { click_link "1 waiting for your yes" }

      assert_current_path approvals_path
      assert_selector "##{dom_id(card, :waiting)}"

      card.update!(state: "denied")
      visit root_path
      assert_selector "##{dom_id(@agent, :home)} h2", text: @agent.name
      within("##{dom_id(@agent, :home)}") { assert_no_text "waiting for your yes" }
    ensure
      page.current_window.resize_to(1400, 1400)
    end
  end
end
