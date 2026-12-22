require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Approval-channel report messages in a self-serve owner's thread replace the
# internal "Approval" chip with the plain-words label naming her assistant,
# while ordinary workspaces keep "Approval".
class SelfServeOwnerReportsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  CALLERS = {
    "the sign-in link you asked for" => "Jane’s sign-in link",
    "the card you stopped waiting on" => "Jane stopped waiting",
    "a message you sent earlier" => "Jane’s earlier message",
    "your answer texted back" => "Jane’s reply by text",
    "your answer held back" => "Jane’s reply not sent",
    "the connect link you sent" => "Jane’s connection link"
  }.freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.update!(name: "Jane")
    @conversation = @agent.conversation || create_conversation(@agent)
  end

  teardown do
    remove_sidecar_settings
  end

  test "her thread names each Approval report for Jane in self-serve; an ordinary owner's says Approval" do
    CALLERS.keys.each_with_index do |from, index|
      @conversation.messages.create!(entry_key: "r#{index}", entry_id: 10 + index, role: "user",
        content: Conversation.received("Report body.", from: from, via: "Approval", answer: "Tell the person what matters."))
    end

    @agent.workspace.update!(self_serve: true)
    get conversation_path(@conversation)
    assert_response :success
    assert_equal CALLERS.values, chips
    assert_equal 0, chips.count("Approval")

    @agent.workspace.update!(self_serve: false)
    get conversation_path(@conversation)
    assert_response :success
    assert_equal [ "Approval" ] * CALLERS.size, chips
  end

  test "an unmapped Approval sender keeps Approval and other channels ignore owner_report" do
    @conversation.messages.create!(entry_key: "u1", entry_id: 10, role: "user",
      content: Conversation.received("Other report.", from: "something else", via: "Approval", answer: "Reply."))
    @conversation.messages.create!(entry_key: "u2", entry_id: 11, role: "user",
      content: Conversation.received("Spoofed.", from: "the sign-in link you asked for", via: "Email", answer: "Reply."))

    @agent.workspace.update!(self_serve: true)
    get conversation_path(@conversation)
    assert_response :success
    assert_equal [ "Approval", "the sign-in link you asked for · Email" ], chips
  end

  private
    def chips
      css_select(".ui-message[data-role=incoming] .ui-incoming__from > span:first-child").map { it.text.strip }
    end
end
