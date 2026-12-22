require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A summary the sidecar records after the reply it was made during goes in live above that last turn, not below
# the reply: the thread still ends on the reply, never on "Earlier messages summarized".
class CompactionSummaryOrderTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    mock_ajent_auth
    visit "/auth/ajent/callback"
    @conversation = create_conversation(User.find_by!(oidc_sub: "42").agents.sole) # tenancy-ok: the test reads the person it signed in
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12(\?.*)?\z}).to_return(body: { status: "idle" }.to_json)
    @asked = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Plan Lisbon")
    @reply = @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "assistant", content: "Here's Lisbon.")
  end
  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a summary recorded after a finished reply arrives above that turn, and the thread still ends on the reply" do
    visit conversation_path(@conversation)
    assert_selector "#message_#{@reply.id}", text: "Here's Lisbon."
    assert_selector "turbo-cable-stream-source[connected]", visible: :all

    summary = @conversation.messages.create!(entry_key: "3", entry_id: 3, role: "summary", content: "<summary>\nThey planned Lisbon.\n</summary>")

    # Above the turn; the thread's day label (thread_times_controller) may sit between them.
    assert_selector "#messages > #message_#{summary.id} ~ #message_#{@asked.id}", visible: :all
    assert_selector "#messages > #message_#{@reply.id}:last-child", visible: :all
  end
end
