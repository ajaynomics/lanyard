require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A new person's first message waits while their agent's fresh Sprite starts:
# the sidecar tries a slow boot again rather than fail (agent/runtime.mjs
# computerEnv). Meanwhile the thread says she is getting set up, not just the
# typing dots, until the sidecar says the Sprite started (Conversation::SpriteImage).
# Only an agent that has never had a Sprite is getting set up: one whose Sprite
# started in another thread is set up, though this thread's own never started.
class ConversationSettingUpTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper
  include ActionCable::TestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    @agent = create_user.agents.sole
    @agent.computer&.destroy!
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "while its fresh Sprite starts, the thread says she's getting set up; once started, the typing dots" do
    assert @conversation.setting_up?
    assert_includes working_frame, "She's getting set up. One moment."

    @conversation.record_sprite_image("registry.example/agent:1")
    assert_not @conversation.reload.setting_up?
    assert_not_includes working_frame, "getting set up"
    assert_includes working_frame, "ui-typing"
  end

  test "a fresh thread on an agent whose Sprite started in another thread shows the typing dots, not getting set up" do
    @conversation.record_sprite_image("registry.example/agent:1")
    @conversation = @agent.conversations.create!(parent: @conversation, durable_id: "13", request_id: "r-13")

    assert_nil @conversation.sprite_image, "this thread's own Sprite has never started"
    assert_not @conversation.setting_up?
    assert_not_includes working_frame, "getting set up"
    assert_includes working_frame, "ui-typing"
  end

  test "a brand-new agent's first turn still says she's getting set up" do
    assert_empty @agent.conversations.where.not(sprite_image: nil)
    assert @conversation.setting_up?
    assert_includes working_frame, "She's getting set up. One moment."
  end

  test "the setting-up text follows the same rule: once to a new agent's texter, never on an agent already set up" do
    @agent.update!(phone_number: "6475550123")
    forms = stub_voipms
    @conversation.text_setting_up(to: "6045550199")
    assert_equal [ Conversation::SETTING_UP ], texts_in(forms), "a brand-new agent says so once"

    @conversation.record_sprite_image("registry.example/agent:1")
    later = @agent.conversations.create!(parent: @conversation, durable_id: "13", request_id: "r-13")
    later.text_setting_up(to: "6045550199")
    assert_equal [ Conversation::SETTING_UP ], texts_in(forms), "an agent already set up texts nothing more"
    assert_nil later.reload.setting_up_texted_at
  end

  test "an agent without a Sprite, or whose computer is held or off, is never getting set up" do
    @agent.computer.update_columns(provider: "local")
    assert_not @conversation.reload.setting_up?
    assert_not_includes working_frame, "getting set up"

    @agent.computer.update_columns(provider: "sprites", held_at: Time.current)
    assert_not @conversation.reload.setting_up?

    @agent.computer.update_columns(held_at: nil, state: "off")
    assert_not @conversation.reload.setting_up?
  end

  private
    def working_frame
      streams = capture_turbo_stream_broadcasts(@conversation) do
        @conversation.receive_frame(seq: (@seq = @seq.to_i + 1), busy: true, tail: "", failure: nil)
      end
      streams.find { it["target"] == "live_conversation_#{@conversation.id}" }.to_html
    end
end
