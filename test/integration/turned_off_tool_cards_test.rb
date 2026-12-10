require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A card still waits after its tool is turned off (APP__DISABLED_TOOLS) until
# it expires, and Needs you keeps it (#903). With no tool to ask, every reader
# of the card titles it from the call's name: Needs you, the Watch, and
# Invocation::Card itself.
class TurnedOffToolCardsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    sign_in_via_ajent
    claim_username
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the signed-in person
    @agent = @user.agents.sole
    @agent.update!(phone_number: "6475550123", asks_every_text: true)
    @conversation = create_conversation(@agent)
    @invocation = ask_to_text
    assert @invocation.awaiting_person?, "the card waits for the person"
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "Needs you lists a waiting card whose tool has since been turned off, titled from its name" do
    with_setting(:app, :disabled_tools, [ "send_text" ]) do
      get approvals_path

      assert_response :success
      assert_includes response.body, "Allow send text?"
    end
  end

  test "the Watch's approve of a card whose tool has since been turned off is refused, not an error" do
    with_setting(:app, :disabled_tools, [ "send_text" ]) do
      post conversation_invocation_approval_path(@conversation, @invocation, format: :json), params: { decision: "approve" }

      assert response.client_error?, "refused as a conflict, not #{response.status}"
      assert @invocation.reload.awaiting_person?, "nothing was allowed"
    end
  end

  test "a card whose tool has since been turned off has no title of its own and falls back to its name" do
    with_setting(:app, :disabled_tools, [ "send_text" ]) do
      invocation = @invocation.reload

      assert_nil invocation.approval_title
      assert_equal "Allow send text?", Invocation::Card.new(invocation).title
    end
  end

  private
    def ask_to_text
      arguments = { "to" => "4165550199", "body" => "Your parcel is here." }
      payload = invocation_payload(@conversation, tool: "send_text", arguments: arguments, call_id: "send_1")
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "send_text", arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: payload[:callId])
    end
end
