require "test_helper"
require_relative "../test_helpers/text_journey_helper"

# Journey 5, plans by text: her agent runs either on the install's plan, lent
# (Agent#basic_plan?), or on her own Claude plan, a key or a gateway. Asked by
# text which plan it is on, it is told the answer; asked to change it, it is
# told the one link that does (Agent::BasicPlan.fixed, the Models page). The
# model's words are stubbed: what is checked is what the agent is given to say,
# and that it reaches her cell whole.
class PlansByTextJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper

  setup { start_journey(self_serve: true) }
  teardown { end_journey }

  test "on the lent plan: asked which, it is told; asked to change it, it texts the Models link, and saving her plan there moves her off the lent plan" do
    @agent.update_column(:model, "anthropic/claude-opus-5-5") # a model her own Claude plan runs
    assert @agent.reload.basic_plan?
    fixed = Agent::BasicPlan.fixed(@agent.workspace, curly: false)

    owner_texts("What plan am I on?")
    told = @submissions.last.dig("definition", "instructions").to_s
    assert_includes told.sub(fixed, ""), Agent::BasicPlan.current(@agent, curly: false), "told its plan as a fact, not only as the answer to a change"

    asked = owner_texts("Change my plan")
    assert_includes @submissions.last.dig("definition", "instructions").to_s, fixed, "told what to answer"
    run_ends(asked, fixed)
    path = Rails.application.routes.url_helpers.workspace_credentials_path(@agent.workspace)
    sent = texts_to_owner.find { it.include?(fixed) && it.include?(path) }
    assert sent, "the link reached her whole: #{texts_to_owner.inspect}"

    # She signs in and follows the exact link the agent texted to connect her own Claude plan.
    link = URI(sent[%r{https?://\S+}])
    assert_equal path, link.path
    sign_in_via_ajent(subject: @owner.oidc_sub, email: @owner.email, name: @owner.name)
    get link.path
    assert_response :ok
    assert_select "form[action='#{link.path}'][method='post']"

    post link.path, params: { credential: { kind: "claude_sub", secret: "sk-ant-oat01-#{"a" * 40}" } }
    assert_redirected_to link.path
    follow_redirect!
    assert_response :ok
    assert_includes response.body, "Saved. Your Claude plan now runs Claude models for your office, from the next message. An assistant with its own Claude plan, key or gateway keeps that."
    assert_not @agent.reload.basic_plan?, "saving her Claude plan moved the agent off the lent plan"

    # Asked again by text (even with the daily nudge reset), the agent is told her own plan and confirms without the lent-plan nudge.
    @owner.update_column(:plan_nudged_at, nil)
    after = owner_texts("What plan am I on?")
    told_after = @submissions.last.dig("definition", "instructions").to_s
    assert_includes told_after, "your own #{Agent::BasicPlan::OWN_NAMES.fetch("claude_sub")}"
    assert_not_includes told_after, Agent::BasicPlan.words(Agent::BasicPlan::LENT, @agent.workspace, curly: false)
    run_ends(after, "You're on your own Claude plan.")
    assert_equal "You're on your own Claude plan.", texts_to_owner.last
    assert_not_includes texts_to_owner.last, Agent::BasicPlan.words(Agent::BasicPlan::NUDGE, @agent.workspace, curly: false)
  end

  # What runs is the credential that can run her agent's model (Agent#thinking_credential_for), so one that can't
  # leaves her on the lent plan, and the agent says so.
  test "with a credential that can't run its model, it is told the lent plan and still can't change it" do
    @agent.update_column(:model, "anthropic/claude-opus-5-5") # the test install lists no Claude model
    @agent.workspace.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => "sk-made-up-journey-openai-key" })
    assert @agent.reload.basic_plan?, "an OpenAI key doesn't run a Claude model"

    owner_texts("What plan am I on?")
    told = @submissions.last.dig("definition", "instructions").to_s
    assert_equal 1, told.scan(Agent::BasicPlan.words(Agent::BasicPlan::LENT, @agent.workspace, curly: false)).size, "told the lent plan, once"
    assert_includes told, Agent::BasicPlan.fixed(@agent.workspace, curly: false), "still told it can't change that"
    assert_not_includes told, Agent::BasicPlan::OWN.split("%{credential}").first.tr("’", "'"), "never told it runs on her own plan"
  end

  test "a fresh sign-up's first agent on the lent plan sends Opus at medium thinking to the sidecar" do
    spare, cell = "4165550199", "6045550188"
    fresh_submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations").to_return(status: 201, body: { id: "77" }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/77/submissions").to_return { |request|
      fresh_submissions << JSON.parse(request.body)
      { status: 202, body: { id: fresh_submissions.size, status: "queued" }.to_json }
    }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/77/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)

    with_fresh_basic_install do
      PhoneNumberOrder.create!(number: spare, state: "spare")
      sign_in_via_ajent(subject: "fresh-basic", email: "fresh.owner@example.test", name: "Fresh Owner", ordinary: false)
      assert_equal edit_sign_up_path, path

      patch sign_up_path, params: {
        sign_up: { agent_name: "Robin", username: "freshowner", number: "(604) 555-0188",
          emergency_notice: "1", terms: "1" }
      }
      assert_redirected_to root_path

      person = User.find_by!(oidc_sub: "fresh-basic") # tenancy-ok: test reads the person it signed in
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
      code = person.approval_phone.reload.code
      assert code, "a verification code was texted to her cell"
      patch settings_approval_phone_path, params: { approval_phone: { code: code }, setup: "1" }
      assert person.approval_phone.reload.confirmed?

      starter = person.starter.reload
      starter.workspace.update!(install_sign_in: true)
      assert starter.workspace.self_serve?
      assert starter.basic_plan?
      assert_equal [ "anthropic/claude-opus-5-5", "medium" ], [ starter.model, starter.thinking_level ]

      id = "9801"
      @listed << { "id" => id, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1",
        "did" => spare, "contact" => cell, "message" => "Plan my week" }
      get text_webhook_path(TOKEN, id: id, from: cell, to: spare, message: "Plan my week")
      assert_equal "ok", response.body
      settle_jobs

      sent = fresh_submissions.sole
      assert_equal "anthropic/claude-opus-5-5", sent.dig("definition", "model")
      assert_equal "medium", sent.dig("definition", "thinkingLevel")

      post "http://127.0.0.1/agent/accesses",
        params: { actorId: starter.user_id.to_s, workspaceId: starter.id.to_s, gateway: false, model: sent.dig("definition", "model") },
        headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal true, response.parsed_body["allowed"], "the sidecar is allowed to run Basic's Opus model on the lent plan"
    end
  ensure
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "on her own Claude plan: asked which, it is told, and told where to change it" do
    # She connected her own Claude key on the Models page, and her agent runs a Claude model on it.
    @agent.update_column(:model, "anthropic/claude-opus-5-5") # the test install lists no Claude model, as own_model_credentials_test
    @agent.workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => "sk-ant-api03-made-up-journey-key" })
    assert_not @agent.reload.basic_plan?

    owner_texts("What plan am I on?")
    told = @submissions.last.dig("definition", "instructions").to_s
    assert_includes told, "your own #{Agent::BasicPlan::OWN_NAMES.fetch("anthropic_key")}", "told it runs on her own plan, by her key"
    assert_includes told, Agent::BasicPlan.link(@agent.workspace), "told the one link that changes it"
  end

  test "on her own ChatGPT sign-in: asked which, it is told her own ChatGPT plan, and where to change it" do
    @agent.update_column(:model, "openai-codex/gpt-6.1-sol") # a model her sign-in runs; the test install lists none
    @agent.workspace.credentials.create!(kind: "chatgpt_sub", name: "ChatGPT sign-in", secret: { "key" => "made-up-header.made-up-claims.made-up-signature" })

    owner_texts("What plan am I on?")
    told = @submissions.last.dig("definition", "instructions").to_s
    assert_includes told, "running on your own ChatGPT plan", "told it runs on her own ChatGPT plan, in the approved words"
    assert_includes told, Agent::BasicPlan.link(@agent.workspace), "told the one link that changes it"
  end

  # Her own gateway is her own plan, never the lent one, whatever model the agent runs.
  test "on her own gateway: asked which, it is told her own plan, not the lent one, and where to change it" do
    @agent.update_column(:model, "anthropic/claude-opus-5-5") # the gateway kind runs Claude's models
    @agent.workspace.credentials.create!(kind: "gateway", name: "AI gateway",
      secret: { "key" => "made-up-gateway-key", "base_url" => "https://gateway.example.test" })

    owner_texts("What plan am I on?")
    told = @submissions.last.dig("definition", "instructions").to_s
    assert_includes told, "your own #{Agent::BasicPlan::OWN_NAMES.fetch("gateway")}", "told it runs on her own plan, by her gateway"
    assert_not_includes Agent::BasicPlan.current(@agent.reload), "AI", "an owner's screen never says AI"
    assert_includes told, Agent::BasicPlan.link(@agent.workspace), "told the one link that changes it"
    assert_not_includes told, Agent::BasicPlan.words(Agent::BasicPlan::LENT, @agent.workspace, curly: false), "never told it is on the lent plan"
  end

  private
    def with_fresh_basic_install(&block)
      settings = [
        [ :pi_durable, :models, [ "local/stand-in", "anthropic/claude-opus-5-5", "anthropic/claude-sonnet-5-5" ] ],
        [ :app, :default_model, nil ],
        [ :app, :default_thinking_level, nil ],
        [ :app, :sign_up_card, true ],
        [ :voipms, :order, true ],
        [ :voipms, :order_cap, 5 ],
        [ :voipms, :order_routing, "account:100001_agents" ],
        [ :voipms, :order_pop, "16" ]
      ]
      settings.reverse.reduce(block) { |inner, (group, key, value)| -> { with_setting(group, key, value, &inner) } }.call
    end
end
