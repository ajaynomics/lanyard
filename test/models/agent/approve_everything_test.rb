require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# Under Approve everything only outside messages,
# invites, money and what only one person may allow still ask every time. The rest runs unasked there, and under any
# other policy still asks every time, with no "Always", as before. Saved sign-ins
# go unasked there; asking someone outside for one still asks.
class Agent::ApproveEverythingTest < ActiveSupport::TestCase
  include AgentTestHelper

  UNASKED = %w[ add_routine campfire_delete_room delete_document disconnect_connector call_api_with_saved_key
    sign_in_with_saved_password ].freeze
  STILL_ASK = %w[ ask_outside_for_sign_in invite_to_workspace telegram_send
    telegram_pin change_phone_number_settings brief_report move_agent change_workspace_member ].freeze

  setup do
    @robin = create_user(name: "Robin", email: "robin@example.test")
    @agent = @robin.agents.sole
    @conversation = create_conversation(@agent)
  end

  test "under Approve everything a delete, a routine, a sign-out or a saved sign-in runs unasked; outside messages, invites and the owner's calls still ask" do
    @agent.workspace.update!(approval_policy: "everything")

    assert_equal UNASKED.index_with(true), UNASKED.index_with { @agent.reload.allows?(tool(it)) }
    assert_equal STILL_ASK.index_with(false), STILL_ASK.index_with { @agent.allows?(tool(it)) }
  end

  test "under any other policy those still ask every time and take no Always" do
    [ "others", nil ].each do |policy|
      @agent.workspace.update!(approval_policy: policy)

      assert_equal UNASKED.index_with(false), UNASKED.index_with { @agent.reload.allows?(tool(it)) }, "policy #{policy.inspect}"
      assert_equal UNASKED.index_with(false), UNASKED.index_with { tool(it).always? }, "policy #{policy.inspect}"
    end
  end

  private
    def tool(name) = "Tool::#{name.camelize}".constantize.new(@conversation.invocations.build(tool_name: name, arguments: {}))
end
