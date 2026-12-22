require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# A self-serve owner's cards on her own screens: in her words, never raw.
class SelfServeCardStatesSystemTest < ApplicationSystemTestCase
  include AgentTestHelper
  include EmailTestHelper
  include CaldavTestHelper

  setup do
    install_sidecar_settings
    # Mail for her assistant, at a short domain.
    install_email_settings
    Rails.application.config.x.mail[:domain] = "mail.example"
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true)
  end

  teardown do
    remove_email_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  # A repeating wake-up's card fell back to "Allow add routine?", our name for it.
  test "a wake-up's card with no time of its own says Set a reminder?, on Needs you and on the card" do
    # Her own calendar, as every self-serve assistant has: without one there is no wake-up tool, so its card asks nothing.
    install_caldav(username: "agent-#{@agent.id}", password: "secret")
    @agent.update!(caldav_username: "agent-#{@agent.id}", caldav_password: "secret")
    conversation = @agent.conversation || create_conversation(@agent)
    card = conversation.invocations.create!(task_id: "7", call_id: "toolu_daily", tool_name: "add_routine",
      arguments: { "schedule" => "every day at 8am", "prompt" => "Brief me." }, digest: "daily", state: "awaiting_person", expires_at: 1.day.from_now)

    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit approvals_path
      assert_selector "#approvals", text: "Set a reminder?"
      assert_no_text(/add routine/i)

      visit approval_path(card)
      assert_selector ".approval", text: "Set a reminder?"
      assert_no_text(/add routine/i)
    end
  ensure
    remove_caldav
    page.current_window.resize_to(1400, 1400)
  end

  # An answered card showed its raw input and result. Hers is its title and state alone.
  test "an answered card shows Done and nothing raw beneath it" do
    conversation = @agent.conversation || create_conversation(@agent)
    card = conversation.invocations.create!(task_id: "7", call_id: "toolu_forgot", tool_name: "forget_note", arguments: { "key" => "door_code" },
      digest: "forgot", state: "succeeded", result: { "forgotten" => "door_code" }, expires_at: 1.day.from_now)

    visit approval_path(card)
    assert_selector ".ui-trace__title", text: "Done"
    find(".ui-trace summary").click
    assert_no_selector ".ui-trace .ui-code"
    assert_no_text "door_code"
    assert_no_text(/forget note/i)
  end

  # Invocation 54: a reminder she allowed that the calendar server then refused.
  # Its error names "agent", "HTTP 400" and an item's id; her card says only
  # that it didn't go through, in her thread and on its own page.
  test "a card she allowed that then failed keeps what she allowed and says it didn't go through, at 390 and 1280" do
    conversation = create_conversation(@agent)
    conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Setting your reminder.",
      tool_calls: [ { "id" => "call_1", "name" => "add_routine" } ])
    error = "The calendar server couldn't save 00000000-0000-4000-8000-000000000001 (HTTP 400)."
    failed = conversation.invocations.create!(task_id: "7", call_id: "call_1", tool_name: "add_routine", digest: "d",
      arguments: { "at" => "2026-12-07T17:29", "prompt" => "Tell your owner: it's 17:29." }, state: "failed", error: error)
    failed.create_approval!(decision: "approve", decided_by: @agent.user)

    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      [ conversation_path(conversation), approval_path(failed) ].each do |path|
        visit path
        within("##{failed.dom_target}") do
          assert_selector "[role=alert]", text: "This didn’t go through. Ask #{@agent.name} to try again."
          assert_no_text "HTTP"
          assert_no_text "calendar server"
        end
      end
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
