require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/email_test_helper"

# "Require own plan now", "we can sign them into my account if
# we want". A self-serve owner's assistant thinks only on a plan or key of her
# own (Credential), or on the install's sign-in an admin lent it
# (Subscriptions::LendingsController). With neither, her first message makes
# no model call: the thread says to connect her plan, and a text or an email
# says so once. A trial or a first assistant no longer stands in for a plan.
# An ordinary workspace runs as before.
class OwnPlanRequiredTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, EmailTestHelper, ActiveJob::TestHelper

  MOBILE = "6045550199"
  CLAUDE_KEY = "sk-ant-api03-made-up-for-tests-only".freeze

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    @texts = stub_voipms
    @owner = create_user(name: "Robin", email: "robin@example.com")
    @assistant = @owner.agents.sole
    @workspace = @assistant.workspace
    @workspace.update!(self_serve: true)
    # Tests run on the free stand-in; this is about a model that needs a plan.
    @assistant.update_columns(phone_number: "4165550123", model: "anthropic/claude-haiku-5-5")
    ApprovalPhone.create!(user: @owner, agent: @assistant, number: MOBILE, confirmed_at: Time.current)
    # Just signed up: on her trial, and this is her first, free assistant (User#starter).
    @owner.update!(trial_ends_at: 2.days.from_now)
    assert_equal @assistant, @owner.starter
    @conversation = create_conversation(@assistant)
    @submissions = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
      .to_return(status: 202, body: { id: 31, status: "placed" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil }.to_json)
    @delivers = ApplicationMailer.method(:delivers?)
    ApplicationMailer.define_singleton_method(:delivers?) { true }
    ActionMailer::Base.deliveries.clear
  end

  teardown do
    ApplicationMailer.define_singleton_method(:delivers?, @delivers)
    remove_voipms_settings
    remove_email_settings
    remove_sidecar_settings
  end

  test "with no plan of her own, her first message in the app makes no model call and the thread says to connect her plan" do
    assert_not @assistant.can_think?
    assert_nil @conversation.submit("Plan my week", request_id: "typed")

    assert_not_requested @submissions
    assert_equal Conversation::Failure::PLAN_NEEDED, @conversation.reload.failure
    assert_equal "I work on your own Claude plan, so I can’t start until it’s connected. Connect it in Settings, then Models, and write to me again.",
      Conversation::Failure.status(@conversation.failure), "her words, with no Stopped in front"
  end

  test "with no plan of her own, her first text makes no model call, and one text back says to connect her plan, however often she writes" do
    2.times { receive_text(it) }

    assert_not_requested @submissions
    assert_equal Conversation::Failure::PLAN_NEEDED, @conversation.reload.failure
    assert_equal [ "Connect your Claude plan in Settings, then Models, so I can start." ], texts_in(@texts.select { it["dst"] == MOBILE }), "one text, once"
  end

  test "with no plan of her own, her first email makes no model call, and one email back links to her Models page" do
    back = Conversation::AnswerBack.to(@assistant, "Email", @owner.email)
    perform_enqueued_jobs do
      @conversation.receive("Plan my week", from: "Robin", via: "Email", request_id: "email:#{@assistant.id}:1", answer_back: back)
    end

    assert_not_requested @submissions
    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ @owner.email ], mail.to
    assert_equal "Connect your Claude plan so I can start", mail.subject
    page = URI.join(DurableAssistants.config(:app, :url).to_s, Rails.application.routes.url_helpers.workspace_credentials_path(@workspace)).to_s
    assert_equal "Hi Robin,\n\nI work on your own Claude plan, so I can’t start until it’s connected. Open Settings, then Models, " \
      "and connect your Claude plan or paste a Claude API key:\n#{page}\n\nThen write to me again and I’ll get to work.\n\n#{@assistant.name}",
      mail.text_part.decoded.strip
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
  test "with no plan and no lending, the sidecar is refused her model request; a tool call still answers; a plan or lending allows it" do
    assert_equal({ "allowed" => false }, ask_access(gateway: false), "a model request")
    assert_equal true, ask_access(tool: true)["allowed"], "a tool call"

    @assistant.update!(install_sign_in: true)
    assert_equal true, ask_access(gateway: false)["allowed"], "lent"
    @assistant.update!(install_sign_in: false)
    @owner.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
    assert_equal true, ask_access(gateway: false)["allowed"], "her own key"
  end

  # A probe found: the credential is picked for the model the request names
  # (a helper carries its own), so the gate asks of that model, not hers.
  test "on an OpenAI model with her own OpenAI key, a request naming a Claude model is refused; naming hers is allowed" do
    @assistant.update_columns(model: "openai/gpt-5.5")
    @owner.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => "sk-proj-made-up-for-tests-only" })

    assert_equal({ "allowed" => false }, ask_access(gateway: false, model: "anthropic/claude-haiku-5-5"), "a Claude model, no Claude plan")
    assert_equal true, ask_access(gateway: false, model: "openai/gpt-5.5")["allowed"], "her own model, on her key"
    assert_equal true, ask_access(gateway: false)["allowed"], "no model named: hers"
  end

  # The gate and the credential pick read one value (requested_model): a model
  # that isn't a name is hers, so neither can ask of one and pick for the other.
  test "with no plan, a request naming its model as anything but a name is refused, as if it named hers" do
    [ [ "anthropic/claude-haiku-5-5" ], { "id" => "anthropic/claude-haiku-5-5" }, "" ].each do |model|
      assert_equal({ "allowed" => false }, ask_access(gateway: false, model: model), model.inspect)
    end
  end

  test "an ordinary workspace's model request is allowed with no plan of its own, as before" do
    @workspace.update!(self_serve: false)
    assert_equal true, ask_access(gateway: false)["allowed"]
  end

  test "a plan of her own on her assistant, her workspace or herself lets her think; an OpenAI key doesn't run her Claude model" do
    @assistant.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => "sk-proj-made-up-for-tests-only" })
    assert_not @assistant.reload.can_think?, "the wrong kind runs nothing"

    [ @assistant, @workspace, @owner ].each do |holder|
      Credential.where(kind: "anthropic_key").delete_all # tenancy-ok: the test's own credentials, one holder at a time
      holder.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })
      assert @assistant.reload.can_think?, holder.class.name
    end
  end

  test "lent the install's sign-in by an admin, to her assistant or to her workspace, she thinks" do
    @assistant.update!(install_sign_in: true)
    assert @assistant.can_think?
    @conversation.submit("Lent to her assistant", request_id: "agent-lent")
    assert_requested @submissions, times: 1

    @assistant.update!(install_sign_in: false)
    @workspace.update!(install_sign_in: true)
    assert @assistant.reload.can_think?, "lent to her workspace"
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

    def receive_text(id)
      back = Conversation::AnswerBack.to(@assistant, "Text", MOBILE)
      @conversation.receive("Plan my week", from: "Robin", via: "Text", request_id: "text:#{@assistant.id}:#{id}", answer_back: back)
    end
end
