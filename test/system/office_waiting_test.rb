require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner whose assistant waits on an approval card: home says so on her card, and the setup line,
# which says only that her number is not ready yet, makes way for it. The office's list never calls her thread
# empty while it shows her greeting or a card.
class OfficeWaitingTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @user.agents.sole
    @agent.workspace.update!(self_serve: true)
    @conversation = create_conversation(@agent)
    ApprovalPhone.create!(user: @user, agent: @agent, number: "5555550100")
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/]+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/?]+(\?.*)?\z}).to_return(body: { status: "waiting" }.to_json)
  end
  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a thread with no message yet lists her greeting, not that it has none" do
    [ 1280, 390 ].each do |width|
      page.current_window.resize_to(width, 900)
      visit conversations_path(lens: "list")
      assert_selector ".conversation-row", text: @agent.name
      assert_no_text "No messages yet"
    end
  end

  test "a card waiting shows on her home card, the setup line goes, and the list names the card" do
    @conversation.invocations.create!(task_id: "7", call_id: "c1", tool_name: "ask_person", arguments: { "question" => "Which evening?" },
      digest: "d", state: "awaiting_person", expires_at: 1.hour.from_now)
    assert_equal 1, @user.needs_you_count

    [ 1280, 390 ].each do |width|
      page.current_window.resize_to(width, 900)
      visit root_path
      assert_selector ".home-card", text: "1 thing waiting for your yes"
      assert_no_text "One step left"

      visit conversations_path(lens: "cards")
      assert_selector ".agent-card", text: "Needs you · 1"

      visit conversations_path(lens: "list")
      assert_selector ".conversation-row", text: @agent.name
      assert_no_text "No messages yet"
    end
  end
end
