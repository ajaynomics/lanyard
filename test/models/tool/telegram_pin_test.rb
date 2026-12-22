require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/passbolt_test_helper"

# Pinning a message its bot sent (docs/telegram.md): Telegram's
# pinChatMessage, with the chat and the id telegram_send answered. It goes
# out as the bot, in a group outside the install, so it asks exactly as a
# send does.
class Tool::TelegramPinTest < ActiveSupport::TestCase
  include AgentTestHelper
  include PassboltTestHelper
  include ActiveJob::TestHelper

  TOKEN = "123456789:AAFakeTokenForTests_only-0123456789abcd".freeze
  GROUP = -1001234567890
  OTHER_GROUP = -1009876543210

  setup do
    install_sidecar_settings
    install_fake_passbolt(name: "Desk bot", uri: "https://api.telegram.org", password: TOKEN)
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent)
    @agent.create_telegram_bot!(vault_entry: "Desk bot", username: "desk_example_bot")
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
  end

  teardown do
    remove_fake_passbolt
    remove_sidecar_settings
  end

  test "a pin asks Telegram's pinChatMessage for the chat and the message id the send returned" do
    receive("telegram_pin", { "chat" => GROUP, "message_id" => 77 }, call_id: "p1")
    invocation = @conversation.invocations.find_by!(call_id: "p1")
    assert invocation.awaiting_person?
    invocation.approve!(by: @alice)

    calls = bot_api_calls do
      receive("telegram_pin", { "chat" => GROUP, "message_id" => 77 }, call_id: "p1")
      perform_enqueued_jobs(only: InvocationCallJob)
    end

    assert_equal [ [ "getMe", {} ], [ "pinChatMessage", { "chat_id" => GROUP, "message_id" => 77 } ] ], calls
    assert invocation.reload.succeeded?, invocation.error
    assert_equal({ "pinned" => true, "chat" => GROUP, "messageId" => 77 }, invocation.result)
  end

  test "a pin asks exactly as a send does: every time, even approving everything, with only Always for this chat" do
    calls = {
      "telegram_send" => { "chat" => GROUP, "text" => "On it." },
      "telegram_pin" => { "chat" => GROUP, "message_id" => 77 }
    }
    send_tool, pin_tool = calls.keys.map { Tool::Catalog.built_in(it) }
    %i[ asks always? every_time? even_approving_everything? always_with_recipients? reaches_others? effect ].each do |rule|
      assert_equal send_tool.public_send(rule), pin_tool&.public_send(rule), "pin's #{rule} is send's"
    end

    @agent.permissions.create!(tool_name: "telegram_send", granted_by: @alice)
    @agent.permissions.create!(tool_name: "telegram_pin", granted_by: @alice)
    asked = calls.to_h do |tool, arguments|
      with_setting(:app, :approvals, "everything") { receive(tool, arguments, call_id: "#{tool}-1") }
      invocation = @conversation.invocations.find_by!(call_id: "#{tool}-1")
      [ tool, [ invocation.awaiting_person?, invocation.always_choices, invocation.always_label, invocation.approval_note.present? ] ]
    end
    assert_equal [ true, [ "recipient" ], "Always for this chat", true ], asked["telegram_send"], "the send, as on main"
    assert_equal asked["telegram_send"], asked["telegram_pin"], "an every-call Always and approve-everything still ask, as for a send"
    assert_match(/every time/, @conversation.invocations.find_by!(call_id: "telegram_pin-1").approval_note)

    @agent.permissions.create!(tool_name: "telegram_pin", recipient: "Telegram chat #{GROUP}", granted_by: @alice)
    receive("telegram_pin", { "chat" => GROUP, "message_id" => 78 }, call_id: "p-allowed")
    receive("telegram_pin", { "chat" => OTHER_GROUP, "message_id" => 79 }, call_id: "p-other")
    assert_not @conversation.invocations.find_by!(call_id: "p-allowed").awaiting_person?, "Always for this chat lets a pin there go"
    assert @conversation.invocations.find_by!(call_id: "p-other").awaiting_person?, "and only there"
  end

  private
    def receive(tool, arguments, call_id:)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation.reload, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end

    # Every Bot API method and parameters asked for while the block runs,
    # answered as Telegram answers pinChatMessage; nothing leaves the test.
    def bot_api_calls
      calls = []
      own = Net::HTTP.singleton_class.instance_methods(false).include?(:start)
      original = Net::HTTP.method(:start)
      Net::HTTP.define_singleton_method(:start) do |host, *rest, **options, &block|
        next original.call(host, *rest, **options, &block) unless host == DurableAssistants::Telegram::HOST
        telegram = Object.new
        telegram.define_singleton_method(:request) do |post|
          method = post.path.split("/").last
          calls << [ method, JSON.parse(post.body) ]
          result = method == "getMe" ? { id: 123456789, is_bot: true, first_name: "Desk", username: "desk_example_bot" } : true
          Net::HTTPOK.new("1.1", "200", "OK").tap { |ok| ok.define_singleton_method(:body) { { ok: true, result: result }.to_json } }
        end
        block.call(telegram)
      end
      yield
      calls
    ensure
      own ? Net::HTTP.define_singleton_method(:start, original) : Net::HTTP.singleton_class.remove_method(:start)
    end
end
