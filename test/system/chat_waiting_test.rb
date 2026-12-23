require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner's thread while her fresh Sprite starts: it says she's getting set up, until a card waits
# on the owner. Then the card comes first, and the thread never says she's getting set up beneath it.
# A fresh boxd computer's first start takes minutes: the thread says so in its own words, until it has started.
class ChatWaitingTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @user.agents.sole
    @agent.workspace.update!(self_serve: true)
    @agent.computer&.destroy!
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
    @conversation.update_columns(status: "running")
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/]+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/?]+(\?.*)?\z}).to_return(body: { status: "running" }.to_json)
  end
  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "while her Sprite starts and nothing waits, the thread says she's getting set up" do
    assert @conversation.setting_up?
    visit conversation_path(@conversation)
    @conversation.receive_frame(seq: 1, busy: true, tail: "", failure: nil)
    assert_selector ".chat__live[data-seq='1']", visible: :all
    assert_text Conversation::SETTING_UP
  end

  test "a question card waiting on the owner: the thread never says she's getting set up" do
    @conversation.invocations.create!(task_id: "7", call_id: "c1", tool_name: "ask_person", arguments: { "question" => "Which evening?" },
      digest: "d", state: "awaiting_person", expires_at: 1.hour.from_now)
    assert @conversation.setting_up?
    assert_equal 1, @conversation.invocations.waiting_on_person.size

    [ 1280, 390 ].each.with_index(1) do |width, seq|
      page.current_window.resize_to(width, 900)
      visit conversation_path(@conversation)
      assert_selector ".needs-you", text: "Needs you"
      # Her run goes on while the card waits, so its frames say she is at work.
      @conversation.receive_frame(seq: seq, busy: true, tail: "", failure: nil)
      assert_selector ".chat__live[data-seq='#{seq}']", visible: :all
      assert_no_text "getting set up"
    end
  end

  test "her fresh boxd computer's first start says her computer is being set up; once it has started, never again" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      with_setting(:pi_durable, :self_serve_boxd, true) do
        @agent.computer.update!(provider: "boxd")
        assert @conversation.reload.setting_up?

        visit conversation_path(@conversation)
        @conversation.receive_frame(seq: 1, busy: true, tail: "", failure: nil)
        assert_selector ".chat__live[data-seq='1']", visible: :all
        assert_text Conversation::SETTING_UP_COMPUTER
        assert_no_text "One moment"

        # The sidecar says the image once the machine has started (Sidecar::SpriteImagesController).
        @conversation.record_sprite_image("registry.example/agent:1")
        @conversation.receive_frame(seq: 2, busy: true, tail: "", failure: nil)
        assert_selector ".chat__live[data-seq='2']", visible: :all
        assert_selector ".chat__live .ui-typing"
        assert_no_text Conversation::SETTING_UP_COMPUTER

        # A later turn, the page opened again, on a warm wake.
        visit conversation_path(@conversation)
        @conversation.reload.receive_frame(seq: 3, busy: true, tail: "", failure: nil)
        assert_selector ".chat__live[data-seq='3']", visible: :all
        assert_no_text Conversation::SETTING_UP_COMPUTER
      end
    end
  end
end
