require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# A self-serve owner's cards in her words, at a phone's width and a laptop's:
# Needs you shows her assistant's face and each card's title; an email card
# says whose address it goes from and that nothing goes before she answers; a
# one-off says when in words and in her assistant's zone. An ordinary
# owner's cards keep their words.
class SelfServeCardWordsTest < ApplicationSystemTestCase
  include AgentTestHelper
  include EmailTestHelper
  include CaldavTestHelper

  PACIFIC = "Pacific Time (US & Canada)"

  setup do
    install_sidecar_settings
    install_email_settings
    install_caldav
    @paperwork = Rails.application.config.x.app[:paperwork_look]
    Rails.application.config.x.app[:paperwork_look] = true # as the office's own install has it
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.update!(name: "Jane", asks_every_email: false, time_zone: PACIFIC, caldav_username: "agent-1", caldav_password: "app-password")
    @agent.workspace.update!(self_serve: true)
    @conversation = create_conversation(@agent)
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/12/wakes}).to_return(body: { rung: true }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "assistant", content: "",
        toolCalls: [ { id: "c1", name: "send_email" }, { id: "c2", name: "add_routine" } ] } ], cursor: 1, more: false }.to_json)
    @conversation.sync!
    @at = 2.days.from_now.in_time_zone(PACIFIC).change(hour: 4, min: 57)
    @when = @at.strftime(@at.year == Time.current.in_time_zone(PACIFIC).year ? "%a %-d %b at 4:57 am" : "%a %-d %b %Y at 4:57 am")
    receive("send_email", { "to" => [ "robin@example.com" ], "subject" => "Friday", "body" => "Two nights.", "in_reply_to" => "abc123@mail.example" }, "c1")
    receive("add_routine", { "at" => @at.strftime("%Y-%m-%dT%H:%M"), "prompt" => "Remind me to call the vet." }, "c2")
  end

  teardown do
    remove_sidecar_settings
    remove_email_settings
    remove_caldav
    Rails.application.config.x.app[:paperwork_look] = @paperwork
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "her cards and Needs you in her words, at #{width}" do
      page.current_window.resize_to(width, height)

      visit approvals_path
      assert_equal "rgb(250, 246, 238)", evaluate_script("getComputedStyle(document.querySelector('.app-header')).backgroundColor"), "her bar is paper, not pink"
      within("#approvals") do
        assert_selector "img.agent-face", count: 2
        assert_no_selector ".ui-avatar"
        assert_text "Send this email?"
        assert_text "Do this once, #{@when} Pacific time?"
      end

      visit approval_path(card("c1"))
      assert_text "Send this email?"
      assert_no_text "In reply to"
      assert_no_text "abc123@mail.example"
      find("summary", text: "What it does").click
      assert_text "Jane sends this from her own address. Nothing goes until you answer."
      assert_button "Yes, this once", exact: true
      assert_button "No", exact: true
      assert_button "Always, for Jane", exact: true
      assert_button "Always, with robin@example.com", exact: true
      assert_no_button "Allow once"
      assert_no_button "Deny"
      assert_link "Open Jane’s conversation"

      visit approval_path(card("c2"))
      assert_text "Do this once, #{@when} Pacific time?"
      assert_no_selector "dt", text: /\AAt\z/
      assert_selector "dt", text: "What she’ll do"
      assert_selector "dd", text: "Remind me to call the vet."
      assert_text "In Jane’s time zone, Pacific time. It happens once."
      assert_button "Yes, this once", exact: true
      assert_button "No", exact: true
      assert_link "Open Jane’s conversation"
    ensure
      page.current_window.resize_to(1400, 1400)
    end
  end

  test "an ordinary owner's cards keep their words" do
    @agent.workspace.update!(self_serve: false)

    visit approval_path(card("c1"))
    assert_text "In reply to"
    assert_button "Allow once"
    assert_button "Deny"
    assert_button "Always for this agent", exact: true
    assert_button "Always with robin@example.com", exact: true
    assert_no_button "Yes, this once"
    assert_no_text "Nothing goes until you answer."
    assert_link "Open Jane's thread"

    visit approval_path(card("c2"))
    assert_text "Wake Jane once,"
    assert_selector "dt", text: "At"
    assert_selector "dt", text: "Prompt"
    assert_text "It runs once, then is gone."
    assert_button "Allow once"
    assert_button "Deny"
  end

  private
    def receive(tool, arguments, call_id)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation.reload, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
    end

    def card(call_id) = @conversation.invocations.find_by!(call_id: call_id)
end
