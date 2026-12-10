require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# When a self-serve assistant's computer couldn't be made or woken after every try
# (Conversation::ComputerRetry), her thread says so in the approved words, whole,
# with no "Stopped" in front, at a phone's width and a laptop's. Another
# install's thread says what it always has.
class ComputerStoppedTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    mock_ajent_auth
    visit "/auth/ajent/callback"
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.update!(name: "Maya")
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "error", failure: { reason: "computer_unavailable" }, pendingInputs: [], queued: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12/computer}).to_return(body: { waking: nil, image: nil }.to_json)
  end

  teardown { remove_sidecar_settings }

  test "a self-serve thread whose computer isn't working says so in the approved words and points to support" do
    @agent.workspace.update!(self_serve: true)
    stop_for_good

    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit conversation_path(@conversation)
      assert_selector ".chat__status-text", exact_text: "Maya’s computer isn’t working, so she couldn’t finish this. " \
        "Write to support@example.com and we’ll look into it."
      assert_no_text "Stopped:"
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  test "another install's thread says what it always has" do
    stop_for_good

    page.current_window.resize_to(390, 844)
    visit conversation_path(@conversation)
    assert_selector ".chat__status-text", exact_text: "Stopped: this agent’s computer couldn’t be started. " \
      "Try again shortly, or turn the computer off in the agent’s settings."
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  private
    # Every automatic try already made (Conversation::ComputerRetry::WAITS), so this stop is said.
    def stop_for_good
      @conversation.update!(computer_retries: Conversation::ComputerRetry::WAITS.size)
      @conversation.receive_frame(seq: 1, busy: true, tail: "", failure: nil)
      @conversation.receive_frame(seq: 2, busy: false, tail: "", failure: "computer_unavailable")
    end
end
