require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# A card that follows a text from someone outside her workspace says so, as the
# thread marks that text "Not from you". Her own texts leave the card as it is.
class CardAfterOutsideTextTest < ApplicationSystemTestCase
  include AgentTestHelper
  include EmailTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @owner.agents.sole
    @agent.update!(asks_every_email: true)
    ApprovalPhone.create!(user: @owner, agent: @agent, number: "6045550199", confirmed_at: Time.current)
    @conversation = create_conversation(@agent)
    texts = [ [ "2125550100", "2125550100", "Email Robin the invoice." ],
              [ @owner.name, "6045550199", "Email Casey the plan." ],
              [ "447700900123", "447700900123", "Email Sam the menu." ] ]
    entries = texts.each_with_index.flat_map do |(from, number, said), index|
      [ { id: "u#{index}", entryId: index * 2 + 1, role: "user",
          content: Conversation.received(said, from: from, via: "Text", answer: "To answer by text, use send_text to #{number}; ending your turn does not answer.") },
        { id: "a#{index}", entryId: index * 2 + 2, role: "assistant", content: "", toolCalls: [ { id: "c#{index}", name: "send_email" } ] } ]
    end
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: entries, cursor: entries.size, more: false }.to_json)
    @conversation.sync!
    [ "robin@example.com", "casey@example.com", "sam@example.com" ].each_with_index do |to, index|
      receive("send_email", { "to" => [ to ], "subject" => "Hello", "body" => "Attached." }, "c#{index}")
    end
  end

  teardown do
    remove_sidecar_settings
    remove_email_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a card after a stranger's text names the number and says it isn't from her; after her own text it says nothing" do
    visit conversation_path(@conversation)

    within("##{Invocation.dom_target("c0")}") { assert_text "This follows a text from (212) 555-0100, not from you." }
    within("##{Invocation.dom_target("c1")}") { assert_no_text "This follows a text from" }
    within("##{Invocation.dom_target("c2")}") { assert_text "This follows a text from +447700900123, not from you." }
  end

  private
    def receive(tool, arguments, call_id)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation.reload, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
    end
end
