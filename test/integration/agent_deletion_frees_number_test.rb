require "test_helper"

# A self-serve owner deletes her agent, its number taken from a spare, her mobile confirmed through it and a card offered by text, from its
# page with its name typed: the number goes back to the pool.
class AgentDeletionFreesNumberTest < ActionDispatch::IntegrationTest
  test "a self-serve owner deletes her agent, its number given from a spare, her mobile confirmed and a card offered by text: the number is a spare again" do
    sign_in_via_ajent(subject: "77", email: "wren@example.com", name: "Wren Example")
    owner = User.find_by!(oidc_sub: "77") # tenancy-ok: the person this test signed in
    owner.personal_workspace.update!(self_serve: true)
    agent = owner.start_agent("Robin")
    ApprovalPhone.create!(user: owner, agent: agent, number: "6045550111", confirmed_at: Time.current)
    order = PhoneNumberOrder.create!(number: "6045550101", state: "spare")
    assert agent.take_spare_number
    assert_equal [ agent.id, "ordered", "6045550101" ], [ order.reload.agent_id, order.state, agent.reload.phone_number ]

    invocation = agent.conversation.invocations.create!(task_id: "7", call_id: "c-1", tool_name: "send_email", digest: "d",
      arguments: { "to" => [ "friend@example.test" ], "subject" => "Hi", "body" => "Hello." }, state: "awaiting_person", expires_at: 1.hour.from_now)
    text = ApprovalText.create!(invocation:, user: owner, agent:, code: "4136", version: "v1", expires_at: 30.minutes.from_now)

    delete agent_path(agent), params: { confirm_name: "Robin" }

    assert_redirected_to root_path
    assert_not Agent.exists?(agent.id)
    assert_equal [ nil, "spare" ], [ order.reload.agent_id, order.state ]
    assert_not ApprovalText.exists?(text.id), "a card it offered by text goes with it" # tenancy-ok: the test's own text
  end
end
