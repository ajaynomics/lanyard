require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# A walk-through, in a browser: a self-serve owner taps Always on a
# card, finds the rule on her assistant's list of what she does without
# asking, taps Ask me first, and the next send asks again. At a phone's width and a
# laptop's, in none of our words.
class SelfServePermissionsSystemTest < ApplicationSystemTestCase
  include AgentTestHelper
  include EmailTestHelper

  BANNED = [
    /\b(?:agents?|tools?|install(?:s|ed|ing|ation)?|threads?|tokens?|connectors?|claude|chatgpt|gpt|opus|sonnet|haiku|gemini|codex)\b/i,
    /\bAI\b/
  ].freeze

  setup do
    install_sidecar_settings
    install_email_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.update!(name: "Jane", asks_every_email: false)
    @agent.workspace.update!(self_serve: true)
    @conversation = create_conversation(@agent)
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/12/wakes}).to_return(body: { rung: true }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "assistant", content: "",
        toolCalls: [ { id: "c1", name: "send_email" }, { id: "c2", name: "send_email" } ] } ], cursor: 1, more: false }.to_json)
    @conversation.sync!
  end

  teardown do
    remove_sidecar_settings
    remove_email_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "Always on a card shows on her list; Ask me first there and the next send asks again, at #{width}" do
      page.current_window.resize_to(width, height)
      receive("send_email", { "to" => [ "robin@example.com" ], "subject" => "Friday", "body" => "Two nights." }, "c1")

      visit conversation_path(@conversation)
      within("##{Invocation.dom_target("c1")}") do
        assert_button "Always, for Jane", exact: true
        assert_no_button "Always for this agent"
      end
      click_on "Always, with robin@example.com"
      assert_selector "##{Invocation.dom_target("c1")}[data-state=approved]", visible: :all

      visit agent_page_path(@agent)
      click_link "What Jane does without asking"
      assert_current_path agent_permissions_path(@agent)
      within("#permissions") { assert_selector "li", text: /Email robin@example.com\s*Since \d{1,2} [A-Z][a-z]{2} \d{4}/ }
      assert_empty BANNED.flat_map { page.text.scan(it) }, "none of our words on her list"

      within("#permissions li", text: "robin@example.com") { click_on "Ask me first" }
      assert_text "Done. Jane will ask you first next time."
      assert_current_path agent_permissions_path(@agent)
      within("#permissions") { assert_no_text "robin@example.com" }
      assert_empty @agent.permissions.reload

      receive("send_email", { "to" => [ "robin@example.com" ], "subject" => "Saturday", "body" => "One night." }, "c2")
      assert @conversation.invocations.find_by!(call_id: "c2").awaiting_person?, "after Ask me first, it asks again"
      visit conversation_path(@conversation)
      within("##{Invocation.dom_target("c2")}") { assert_button "Yes, this once" }
    ensure
      page.current_window.resize_to(1400, 1400)
    end
  end

  private
    def receive(tool, arguments, call_id)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation.reload, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
    end
end
