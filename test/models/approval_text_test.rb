require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class ApprovalTextTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @alice = create_user(name: "Alice", email: "alice@example.test")
    @agent = @alice.agents.sole
  end

  test "destroying an agent removes approval texts for its own calls" do
    call = make_invocation(@agent, "call-same")
    text = make_approval_text(invocation: call, user: @alice, agent: @agent)

    @agent.destroy!

    assert_not ApprovalText.exists?(text.id) # tenancy-ok: proving the destroyed agent's texted card is gone
    assert_not Invocation.exists?(call.id) # tenancy-ok: proving the destroyed agent's call is gone
  end

  test "destroying an agent removes approval texts naming it directly" do
    other_agent = @alice.start_agent("Helper")
    other_call = make_invocation(other_agent, "call-other")
    # Exercises Agent#approval_texts directly, isolated from Invocation#approval_texts.
    text = make_approval_text(invocation: other_call, user: @alice, agent: @agent)

    @agent.destroy!

    assert_not ApprovalText.exists?(text.id) # tenancy-ok: proving Agent#approval_texts removed the row naming it
    assert Invocation.exists?(other_call.id) # tenancy-ok: proving the other agent's call stays
  end

  test "destroying an invocation removes its approval texts while keeping the agent and person" do
    call = make_invocation(@agent, "call-inv")
    text = make_approval_text(invocation: call, user: @alice, agent: @agent)

    call.destroy!

    assert_not ApprovalText.exists?(text.id) # tenancy-ok: proving the destroyed call's texted card is gone
    assert Agent.exists?(@agent.id) # tenancy-ok: proving the agent stays
    assert User.exists?(@alice.id) # tenancy-ok: proving the person stays
  end

  test "destroying a user removes their approval texts on another person's agent" do
    bob = create_user(name: "Bob", email: "bob@example.test")
    call = make_invocation(@agent, "call-user")
    text = make_approval_text(invocation: call, user: bob, agent: @agent)

    bob.destroy!

    assert_not ApprovalText.exists?(text.id) # tenancy-ok: proving the destroyed person's texted card is gone
    assert Invocation.exists?(call.id) # tenancy-ok: proving the other person's call stays
  end

  # voip.ms's ids are numbers, rising; Telnyx's are "telnyx:<uuid>", in no
  # order. A reply is read once by either: the same id again is :read, and only
  # an older voip.ms number is ordered before the last.
  test "a reply is read once by its id, a voip.ms number or a Telnyx id, and only numbers are ordered" do
    text = make_approval_text(invocation: make_invocation(@agent, "call-ids"), user: @alice, agent: @agent)

    assert_nil text.answer("thanks", id: 900)
    assert_equal "900", text.reload.last_reply_id
    assert_equal :read, text.answer("thanks", id: 900)
    assert_equal :read, text.answer("no", id: 899), "an older yes or no"
    assert_nil text.answer("thanks", id: 899), "older other words reach the thread"
    assert_nil text.answer("thanks", id: 1000), "1000 is after 900, not before it as a string would be"
    assert_equal "1000", text.reload.last_reply_id

    assert_nil text.answer("thanks", id: "telnyx:b0f1")
    assert_equal :read, text.answer("thanks", id: "telnyx:b0f1")
    assert_nil text.answer("thanks", id: "telnyx:a0f1"), "Telnyx ids have no order: another is a new text"
    assert_equal "telnyx:a0f1", text.reload.last_reply_id
  end

  private
    def make_invocation(agent, call_id)
      agent.conversation.invocations.create!(task_id: "task-#{call_id}", call_id: call_id,
        tool_name: "send_text", arguments: {}, digest: "digest-#{call_id}",
        state: "awaiting_person", expires_at: 1.hour.from_now)
    end

    def make_approval_text(invocation:, user:, agent:)
      ApprovalText.create!(invocation: invocation, user: user, agent: agent,
        code: "1234", version: "v1", expires_at: 1.hour.from_now)
    end
end
