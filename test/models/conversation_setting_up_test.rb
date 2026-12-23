require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A new person's first message waits while their agent's fresh Sprite starts:
# the sidecar tries a slow boot again rather than fail (agent/runtime.mjs
# computerEnv). Meanwhile the thread says she is getting set up, not just the
# typing dots, until the sidecar says the Sprite started (Conversation::SpriteImage).
# Only an agent that has never had a Sprite is getting set up: one whose Sprite
# started in another thread is set up, though this thread's own never started.
# A boxd computer's first start pulls its image for minutes, so its thread says
# so in its own words.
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

  test "the setting-up text is kept in the thread it answers, as her agent's, once, and starts no turn" do
    @agent.update!(phone_number: "6475550123")
    forms = stub_voipms
    kept = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/sent-texts").to_return { |request| kept << JSON.parse(request.body); { body: "{}" } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    runs = stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/(submissions|continuations)})

    2.times { @conversation.text_setting_up(to: "6045550199") }

    assert_equal [ Conversation::SETTING_UP ], texts_in(forms)
    assert_equal 1, kept.size
    assert_equal Conversation::SETTING_UP, kept.sole["content"].split("\n\n", 2).last
    assert_match(/\A\[Text you sent to 6045550199\./, kept.sole["content"])
    assert_equal({ "sender" => @agent.name }, kept.sole["author"])
    assert_not_requested runs
  end

  # Nothing in a text the app sent is masked, a code or a key. The approval
  # code's digits never reach the thread: ApprovalPhoneCodeJob sends ApprovalPhone#code_text_masked.
  test "a text the app sent is kept in its thread whole, a code and a key in it too" do
    kept = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/sent-texts").to_return { |request| kept << JSON.parse(request.body); { body: "{}" } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    words = "Your code is 482913. API_KEY=fakefakefake01"

    @conversation.record_sent_text(words, to: "6045550199", request_id: "whole")

    assert_equal words, kept.sole["content"].split("\n\n", 2).last
  end

  test "a setting-up text any carrier refused or may have sent is reported, never raised, and kept nowhere" do
    @agent.update!(phone_number: "6475550123")
    kept = stub_request(:post, "#{SIDECAR}/v1/conversations/12/sent-texts")
    send_text = DurableAssistants::Voipms.method(:send_text)
    [ DurableAssistants::Carrier::Error.new("Telnyx refused it.", reason: :refused),
      DurableAssistants::Carrier::Unconfirmed.new(attempt: DurableAssistants::Carrier::Error.new("Telnyx timed out.", reason: :read_timeout)) ].each do |refusal|
      @conversation.update_column(:setting_up_texted_at, nil)
      DurableAssistants::Voipms.define_singleton_method(:send_text) { |**| raise refusal }
      assert_error_reported(refusal.class) { @conversation.text_setting_up(to: "6045550199") }
    end
    assert_not_requested kept
  ensure
    DurableAssistants::Voipms.define_singleton_method(:send_text, send_text) if send_text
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

  test "while its fresh boxd computer starts, the thread says the computer is being set up and texts once; once started, the typing dots" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      @agent.computer.update!(provider: "boxd", state: "on")
      @agent.update!(phone_number: "6475550123")
      forms = stub_voipms

      assert @conversation.reload.setting_up?
      frame = working_frame
      assert_includes frame, Conversation::SETTING_UP_COMPUTER
      assert_not_includes frame, "One moment"

      @conversation.text_setting_up(to: "6045550199")
      assert_equal [ Conversation::SETTING_UP ], texts_in(forms), "a text keeps the words it had"

      @conversation.record_sprite_image("registry.example/agent:1")
      assert_not @conversation.reload.setting_up?
      frame = working_frame
      assert_not_includes frame, Conversation::SETTING_UP_COMPUTER
      assert_includes frame, "ui-typing"
    end
  end

  test "a Sprite's first start keeps its own words, not the boxd computer's" do
    assert @conversation.setting_up?
    assert_not_includes working_frame, Conversation::SETTING_UP_COMPUTER
  end

  private
    def working_frame
      streams = capture_turbo_stream_broadcasts(@conversation) do
        @conversation.receive_frame(seq: (@seq = @seq.to_i + 1), busy: true, tail: "", failure: nil)
      end
      streams.find { it["target"] == "live_conversation_#{@conversation.id}" }.to_html
    end
end
