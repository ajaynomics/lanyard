require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# At the install's cap on awake computers, a self-serve owner's thread says
# so in the approved words, as her own and with no "Stopped" in front, at a phone's
# width and a laptop's (Conversation::Failure::COMPUTERS_FULL).
class ComputersFullSystemTest < ApplicationSystemTestCase
  include AgentTestHelper

  TEXT = "I can't use my computer right now. Example has been told.".freeze
  EMAIL = "I can’t use my computer right now, and the Example team has been told.".freeze

  setup do
    install_sidecar_settings
    mock_ajent_auth
    visit "/auth/ajent/callback"
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.workspace.update!(self_serve: true)
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "error", failure: { reason: "computers_busy" }, pendingInputs: [], queued: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12/computer}).to_return(body: { waking: nil, image: nil }.to_json)
  end

  teardown { remove_sidecar_settings }

  test "at the cap, the owner's thread says plainly that her computer can't be used and the team has been told" do
    with_setting(:app, :name, "Example") do
      assert_equal({ text: TEXT, email: EMAIL }, Conversation::Failure.computers_full)
      @conversation.receive_frame(seq: 1, busy: true, tail: "", failure: nil)
      @conversation.receive_frame(seq: 2, busy: false, tail: "", failure: "computers_busy")

      [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
        page.current_window.resize_to(width, height)
        visit conversation_path(@conversation)
        assert_selector ".chat__status-text", exact_text: EMAIL
        assert_no_text "Stopped: I can"
        assert_no_text TEXT
      end
    end
  end
end
