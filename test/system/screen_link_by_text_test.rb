require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# The live case on a live install, 7 Dec 2026: her owner texted "show me
# your screen", and Jane took a screenshot and described it. She sends her
# screen link instead: a bare link short enough to text, which opens
# her live screen for her owner signed in, and asks anyone else to sign in.
#
# voip.ms and the sidecar are stand-ins, and the test plays her model as the
# suite's scripted model does: it calls screen_link, then ends her run with
# the link in words, which go back by text (Conversation::AnswerBack). The
# text, the tool, the link and the screen page run for real.
class ScreenLinkByTextTest < ApplicationSystemTestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  CELL = "6045550199"
  SCREEN_LINK = %r{x\.test/s/[0-9A-Za-z-]+}

  setup do
    install_sidecar_settings
    install_voipms_settings
    sign_in_via_ajent(name: "Ines")
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @jane = name_agent(@owner.agents.sole, "Jane")
    @jane.update!(phone_number: "6475550123")
    @jane.create_computer!(provider: "sprites", state: "on")
    ApprovalPhone.create!(user: @owner, agent: @jane, number: CELL, confirmed_at: Time.current)
    @conversation = create_conversation(@jane)
    @texts = stub_voipms
    @told = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @told << JSON.parse(request.body)
      { status: 202, body: { id: @told.size, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/computer}).to_return(body: { waking: "warm" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12\?}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "show me your screen: her text back holds a bare link of at most 70 characters, which opens her live screen for her owner and asks anyone else to sign in" do
    TextReceiveJob.perform_now("900", from: CELL, to: @jane.phone_number, body: "show me your screen", at: Time.current)
    assert_match "show me your screen", @told.last["content"]
    assert_match "send them the link from screen_link, not a screenshot", @jane.reload.definition([])[:instructions],
      "her standing instructions say what the scripted model does"

    link = with_setting(:app, :url, "https://x.test") { screen_link }
    run_ends("Here is my screen, live for 10 minutes: #{link}")

    to_cell = texts_in(@texts.select { it["dst"] == CELL && it["did"] == @jane.phone_number })
    assert_equal [ Conversation::SETTING_UP ], to_cell[...-2], "her first text, while her computer starts for her"
    assert_equal [ Conversation::AnswerBack.screen_line, link ], to_cell.last(2), "her answer: the approved line, then the bare link, not her words"
    texted = to_cell.grep(SCREEN_LINK).sole
    sent = texted[SCREEN_LINK]
    assert_equal link, sent
    assert_operator sent.length, :<=, 70, sent
    assert_match(/\A[A-Za-z0-9 .,:\/-]+\z/, texted, "plain GSM-7")

    path = URI("https://#{sent}").path
    visit path
    assert_current_path conversation_screen_path(@conversation)
    assert_selector "[data-controller~=screen] [data-screen-target=display]"

    # Someone else, in a browser session of their own (no request of hers can sign it in).
    using_session(:signed_out) do
      visit path
      assert_current_path sign_in_path
    end
  end

  private
    # Her scripted call to screen_link, as the sidecar makes it, and the link it gives.
    def screen_link
      arguments = {}
      payload = invocation_payload(@conversation, tool: "screen_link", arguments: arguments, call_id: "c1")
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: "c1", tool: "screen_link", arguments: arguments,
        digest: payload[:digest]).deep_symbolize_keys.dig(:result, :link)
    end

    # Her run on the text ends with `reply`: the thread takes it in, and the last frame settles the run.
    def run_ends(reply)
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [
        { id: "u-900", entryId: 1, role: "user", content: "[Text]", requestId: "text:#{@jane.id}:900" },
        { id: "a-900", entryId: 2, role: "assistant", content: reply } ], cursor: nil, more: false }.to_json)
      conversation = @conversation.reload
      conversation.receive_frame(seq: 1, busy: true, tail: reply, failure: nil)
      perform_enqueued_jobs { conversation.receive_frame(seq: 2, busy: false, tail: "", failure: nil) }
      conversation.receive_frame(seq: 3, busy: false, tail: "", failure: nil)
    end
end
