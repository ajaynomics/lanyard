require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A workspace with no credential of its own runs on the install's
# plan, at Opus medium, with a nudge and no cutoff. Its own credential comes
# first; the lent plan otherwise, with no admin lending it.
class LentByDefaultTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  HAIKU = "anthropic/claude-haiku-5-5".freeze
  OPUS = "anthropic/claude-opus-5-5".freeze

  setup do
    install_sidecar_settings
    @owner = create_user(name: "Robin", email: "robin@example.com")
    @agent = @owner.agents.sole
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true)
    # Tests run on the free stand-in; this is about a model that needs a plan.
    @agent.update_columns(model: HAIKU)
    @conversation = create_conversation(@agent)
    @submissions = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
      .to_return(status: 202, body: { id: 31, status: "placed" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil }.to_json)
  end

  teardown { remove_sidecar_settings }

  test "a new self-serve workspace with no credential runs on the install's plan, at Opus, without an admin lending it" do
    assert_not @workspace.install_sign_in?
    assert_not @agent.install_sign_in?

    assert @agent.can_think?
    assert @agent.basic_plan?
    assert_equal OPUS, @agent.running_model
    assert_equal "Opus 5.5", Conversation::StatusLine.new(@conversation).short_model_name

    @conversation.submit("Plan my week", request_id: "typed")

    assert_requested @submissions
    assert_not_equal Conversation::Failure::PLAN_NEEDED, @conversation.reload.failure
  end

  test "its owner is nudged, once a day, to connect her own plan" do
    assert @agent.on_lent_plan?
    assert_match "You can connect your own Claude plan or gateway any time", Agent::BasicPlan.daily(@agent)
    assert_nil Agent::BasicPlan.daily(@agent), "once a day"
  end

  test "a self-serve agent on a model that needs no plan runs that model, not the basic plan's" do
    @agent.update_columns(model: "local/stand-in")

    assert @agent.can_think?
    assert_not @agent.basic_plan?
    assert_equal "local/stand-in", @agent.running_model
  end

  test "a self-serve workspace with its own credential runs on it, on its own model" do
    @workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in", secret: { "key" => "sk-ant-oat01-#{"a" * 40}" })
    @agent.reload

    assert @agent.can_think?
    assert_not @agent.basic_plan?
    assert_equal "claude_sub", @agent.thinking_credential.kind
    assert_equal HAIKU, @agent.running_model

    @conversation.submit("Plan my week", request_id: "typed")

    assert_requested @submissions
  end
end
