require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# What a self-serve owner's assistant thinks on (Agent#can_think?): her own
# plan or key (Credential) for her model, on her assistant, her workspace or
# herself; else the install's plan, lent with no admin's say (LentByDefaultTest),
# at the basic plan's Opus. Every model request the sidecar makes asks here too
# (Sidecar::AccessesController). An ordinary workspace runs as before.
class PlanGateTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  CLAUDE_KEY = "sk-ant-api03-made-up-for-tests-only".freeze
  HAIKU = "anthropic/claude-haiku-5-5".freeze
  GPT = "openai/gpt-5.5".freeze

  setup do
    install_sidecar_settings
    @owner = create_user(name: "Robin", email: "robin@example.com")
    @assistant = @owner.agents.sole
    @workspace = @assistant.workspace
    @workspace.update!(self_serve: true)
    # Tests run on the free stand-in; this is about a model that needs a plan.
    @assistant.update_columns(model: HAIKU)
    @conversation = create_conversation(@assistant)
    @submissions = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
      .to_return(status: 202, body: { id: 31, status: "placed" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil }.to_json)
  end

  teardown { remove_sidecar_settings }

  test "an agent whose stored model is Sonnet, with no plan of her own, thinks on Basic's model and keeps her own" do
    @assistant.update_columns(model: "anthropic/claude-sonnet-5-5")

    assert @assistant.can_think?
    assert_equal Agent::BASIC_MODEL, @assistant.running_model
    @conversation.submit("Plan my week", request_id: "on-basic")
    assert_requested @submissions, times: 1
    assert_equal "anthropic/claude-sonnet-5-5", @assistant.reload.model, "her stored model is untouched"
  end

  test "an agent whose stored model the install's plan doesn't run, with no plan of her own, thinks on Basic's model" do
    @assistant.update_columns(model: GPT)

    assert @assistant.can_think?
    assert_equal Agent::BASIC_MODEL, @assistant.running_model
    @conversation.submit("Plan my week", request_id: "gpt-on-basic")
    assert_requested @submissions, times: 1
    assert_nil @conversation.reload.failure
  end

  test "with her own Claude key, on her workspace, she thinks" do
    @workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })

    @conversation.submit("Plan my week", request_id: "own-key")

    assert_requested @submissions, times: 1
    assert_nil @conversation.reload.failure
  end

  # A run the sidecar starts or continues on its own (a held message,
  # /compact, a helper, a computer retry, a phone report, a turn already under
  # way) never passes Submission#deliver; every model request asks here.
  test "with no plan of her own, her model request is allowed, on the install's plan; a tool call still answers" do
    assert_equal true, ask_access(gateway: false)["allowed"], "a model request"
    assert_equal true, ask_access(tool: true)["allowed"], "a tool call"
  end

  # The credential is picked for the model the request names (a helper
  # carries its own), so the gate asks of that model, not hers.
  test "a request naming a model the install's plan doesn't run, with no key of hers for it, is refused; a Claude model is allowed" do
    assert_equal({ "allowed" => false }, ask_access(gateway: false, model: GPT), "OpenAI, no OpenAI key")
    assert_equal true, ask_access(gateway: false, model: HAIKU)["allowed"], "Claude, on the install's plan"

    @owner.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => "sk-proj-made-up-for-tests-only" })
    assert_equal true, ask_access(gateway: false, model: GPT)["allowed"], "OpenAI, on her own key"
  end

  # The gate and the credential pick read one value (requested_model): a model
  # that isn't a name is the one she runs, so neither can ask of one and pick for the other.
  test "a request naming its model as anything but a name is asked of the model she runs" do
    @assistant.update_columns(model: GPT)
    assert_equal({ "allowed" => false }, ask_access(gateway: false, model: GPT), "her stored model, named")
    [ [ GPT ], { "id" => GPT }, "" ].each do |model|
      assert_equal true, ask_access(gateway: false, model: model)["allowed"], "#{model.inspect}: Basic's model, which she runs"
    end
  end

  test "an ordinary workspace's model request is allowed with no plan of its own, as before" do
    @workspace.update!(self_serve: false)
    assert_equal true, ask_access(gateway: false)["allowed"]
  end

  test "a plan of her own on her assistant, her workspace or herself is the one she thinks on; an OpenAI key doesn't run her Claude model" do
    @assistant.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => "sk-proj-made-up-for-tests-only" })
    assert_nil @assistant.reload.thinking_credential, "the wrong kind runs nothing"
    assert @assistant.basic_plan?, "so she is on the install's plan"

    [ @assistant, @workspace, @owner ].each do |holder|
      Credential.where(kind: "anthropic_key").delete_all # tenancy-ok: the test's own credentials, one holder at a time
      holder.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
      assert_equal holder, @assistant.reload.thinking_credential.owner, holder.class.name
      assert_not @assistant.basic_plan?, holder.class.name
    end
  end

  test "an ordinary workspace runs on the install's models as before" do
    @workspace.update!(self_serve: false)

    @conversation.submit("Plan my week", request_id: "ordinary")

    assert_requested @submissions, times: 1
    assert_nil @conversation.reload.failure
  end

  private
    def ask_access(**grants)
      post "/agent/accesses", params: { actorId: @assistant.user_id.to_s, workspaceId: @assistant.id.to_s, **grants }, headers: rails_bearer, as: :json
      assert_response :ok
      response.parsed_body
    end
end
