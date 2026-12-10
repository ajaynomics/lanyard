require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# Pinning a message in a Telegram group goes out as the agent's bot, as a
# send does, so its person sees the same card: asked every time, with only
# Always for this chat, which then shows on the bot's channel to remove.
class TelegramPinSystemTest < ApplicationSystemTestCase
  include AgentTestHelper
  include PassboltTestHelper

  TOKEN = "123456789:AAFakeTokenForTests_only-0123456789abcd".freeze
  GROUP = -1001234567890

  setup do
    install_sidecar_settings
    install_fake_passbolt(name: "Desk bot", uri: "https://api.telegram.org", password: TOKEN)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.create_telegram_bot!(vault_entry: "Desk bot", username: "desk_example_bot")
    @conversation = create_conversation(@agent)
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/12/wakes}).to_return(body: { rung: true }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "assistant", content: "",
        toolCalls: [ { id: "c1", name: "telegram_send" }, { id: "c2", name: "telegram_pin" } ] } ], cursor: 1, more: false }.to_json)
    @conversation.sync!
  end

  teardown do
    remove_fake_passbolt
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a Telegram pin asks for approval exactly as a send does" do
    receive("telegram_send", { "chat" => GROUP, "text" => "The plan: https://example.com/plan" }, "c1")
    receive("telegram_pin", { "chat" => GROUP, "message_id" => 77 }, "c2")

    visit conversation_path(@conversation)
    send_card, pin_card = %w[ c1 c2 ].map { "##{Invocation.dom_target(it)}" }
    within(send_card) { assert_text "Send a Telegram message to chat #{GROUP} as #{@agent}?" }
    within(pin_card) { assert_text "Pin a Telegram message in chat #{GROUP} as #{@agent}?" }
    buttons = [ send_card, pin_card ].map { |card| within(card) { all("button").map(&:text) } }
    assert_equal [ "Allow once", "Always for this chat", "Deny" ], buttons.first, "the send's card, as on main"
    assert_equal buttons.first, buttons.last, "the pin offers what the send offers, and no Always for this agent"
    [ send_card, pin_card ].each do |card|
      within(card) do
        assert_text "ask every time, even where everything else is allowed"
        assert_text "Always for this chat covers Telegram chat #{GROUP} only"
      end
    end

    within(pin_card) { click_on "Always for this chat" }
    assert_selector "#{pin_card}[data-state=approved]", visible: :all
    assert_selector "#{send_card}[data-state=awaiting_person]", visible: :all
    assert_equal [ [ "telegram_pin", "Telegram chat #{GROUP}" ] ], @agent.permissions.reload.pluck(:tool_name, :recipient)

    visit agent_channels_path(@agent)
    within("#telegram") do
      within("li", text: /Telegram chat #{GROUP}\s*Sent without asking/) { click_on "Remove" }
    end
    within("dialog#confirm[open]") { click_on "Remove" }
    within("#telegram") { assert_no_text "Telegram chat #{GROUP}" }
    assert_empty @agent.permissions.reload
  end

  private
    def receive(tool, arguments, call_id)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation.reload, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
    end
end
