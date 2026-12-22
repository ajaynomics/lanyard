require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class UiuxNarrowDesktopLayoutTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    claim_username
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the signed-in person
    @agent = @user.agents.sole
    @conversation = create_conversation(@agent)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/\d+}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "conversation header renders desktop sidebar collapse toggle" do
    get conversation_page_path(@conversation)
    assert_response :success
    assert_select ".chat-layout[data-controller~='sidebar-resize']"
    assert_select ".chat__header button.chat__sidebar-toggle[aria-controls='agents_panel'][aria-expanded='true'][data-action='sidebar-resize#toggle']"
  end

  test "long task alarm folds to its subject line while short task alarm stays inline" do
    short_content = Conversation.received("Call the dentist.", from: "your calendar", via: "Task alarm", answer: "Done.")
    long_body = "Subject: Reminder: Scoreboard check\nDate: 2026-12-16\n\n#{"Check all metrics carefully. " * 15}"
    long_content = Conversation.received(long_body, from: "your calendar", via: "Task alarm", answer: "Done.")

    short_msg = @conversation.messages.create!(entry_key: "alarm-short", entry_id: 1, role: "user", content: short_content)
    long_msg = @conversation.messages.create!(entry_key: "alarm-long", entry_id: 2, role: "user", content: long_content)

    get conversation_page_path(@conversation)
    assert_response :success
    assert_select "##{dom_id(short_msg)} details.ui-reasoning", count: 0
    assert_select "##{dom_id(short_msg)} .ui-bubble", text: /Call the dentist\./
    assert_select "##{dom_id(long_msg)} details.ui-reasoning > summary", text: /Reminder: Scoreboard check/
  end

  test "layout stylesheet caps sidebar proportionally and uses chat container queries" do
    css = Rails.root.join("app/assets/stylesheets/layout.css").read
    assert_match(/min\(28rem,\s*34vw\)/, css)
    assert_match(/container:\s*chat \/ inline-size/, css)
    assert_match(/@container chat \(max-width:\s*44rem\)/, css)
  end
end
