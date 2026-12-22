require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The install's AI gateway (AiGateway): the workspaces in
# GATEWAY__WORKSPACE_IDS are client workspaces, whose agents see and call only
# the gateway's models; no other workspace's agents see or call them. Held
# where the models are listed and at every model request the sidecar asks
# about (POST /agent/accesses, `gateway`).
class AiGatewayTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  GATEWAY = "gateway/bedrock/claude-sonnet-5-5".freeze
  OTHER = "anthropic/claude-sonnet-5-5".freeze

  setup do
    install_sidecar_settings
    @owner = create_user(name: "Owner", email: "operator@example.com")
    @agent = @owner.agents.sole
    @workspace = @agent.workspace
    @client = Workspace.make(name: "Client workspace", owner: @owner)
    @client_agent = @owner.start_agent("Client helper", workspace: @client)
  end
  teardown { remove_sidecar_settings }

  test "blank lists no client workspace: no workspace sees or may call a gateway model" do
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: {
      models: [ { id: OTHER, name: "Claude Sonnet 5.5", thinkingLevels: %w[ low medium high ] },
                { id: GATEWAY, name: "Claude Sonnet 5.5", thinkingLevels: %w[ low medium high ] } ],
      signedIn: %w[ anthropic ]
    }.to_json)
    assert_equal [], AiGateway.workspace_ids
    [ @workspace, @client ].each do |workspace|
      assert_empty ModelCatalog.choices(workspace: workspace).map(&:id).grep(/\Agateway\//), workspace.name
      assert_includes ModelCatalog.choices(workspace: workspace).map(&:id), OTHER
    end
    assert_not @agent.update(model: GATEWAY)
    assert_includes @agent.errors[:model], "is not included in the list"
    assert_refused @agent, gateway: true, because: "gateway_not_allowed"
    assert_allowed @agent, gateway: false
  end

  test "a client workspace sees and may call only gateway models; any other sees and may call none" do
    listing @client do
      client_choices = ModelCatalog.choices(workspace: @client).map(&:id)
      assert_equal %w[ gateway/bedrock/claude-opus-5-5 gateway/bedrock/claude-sonnet-5-5 ], client_choices
      assert_equal client_choices, ModelCatalog.for_helpers(@client).pluck(:id), "a helper too"
      assert_empty ModelCatalog.choices(workspace: @workspace).map(&:id).grep(/\Agateway\//)
      assert_equal [ "gateway/bedrock/claude-sonnet-5-5" ], ModelCatalog.matching("sonnet", workspace: @client).map(&:id)

      assert @client_agent.update(model: GATEWAY)
      assert_allowed @client_agent, gateway: true
      assert_equal [ GATEWAY, nil ], ModelCatalog.for_helper(@client_agent, model: GATEWAY), "a workflow step may name a gateway model"
      assert_raises(ModelCatalog::Unoffered, "but not another provider's") { ModelCatalog.for_helper(@client_agent, model: OTHER) }
      assert_raises(ModelCatalog::Unoffered) { ModelCatalog.for_helper(@agent, model: GATEWAY) }
      assert_not @client_agent.update(model: OTHER), "a client workspace's agent can't choose another provider"
      assert_refused @client_agent, gateway: false, because: "gateway_only"

      assert_not @agent.update(model: GATEWAY)
      assert_refused @agent, gateway: true, because: "gateway_not_allowed"
      assert_allowed @agent, gateway: false
    end
  end

  test "an agent already on another provider's model is refused at its next call once its workspace is listed, saying why" do
    assert_not AiGateway.route?(@client_agent.model)
    assert_allowed @client_agent, gateway: false
    listing @client do
      assert_refused @client_agent, gateway: false, because: "gateway_only"
    end
    assert_equal "Stopped: this workspace uses only the AI gateway’s models. Choose one of them in the agent’s settings.",
      Conversation::Failure.sentence("gateway_only")
  end

  test "a client workspace refuses a check that says neither which side it is on nor that it is a tool's" do
    listing @client do
      assert_refused @client_agent, because: "gateway_only"
      assert_allowed @client_agent, tool: true
      assert_allowed @client_agent, gateway: true, tool: true
      assert_refused @client_agent, gateway: false, tool: true, because: "gateway_only"
    end
    assert_allowed @client_agent
    assert_allowed @agent, tool: true
  end

  test "an agent whose workspace is taken off the list is refused at its next gateway call, saying why" do
    listing @client do
      @client_agent.update!(model: GATEWAY)
      assert_allowed @client_agent, gateway: true
    end
    assert_refused @client_agent, gateway: true, because: "gateway_not_allowed"
    assert_equal "Stopped: this workspace can’t use the AI gateway’s models. Choose another model in the agent’s settings.",
      Conversation::Failure.sentence("gateway_not_allowed")
  end

  test "a new agent starts on its workspace's side of the line, the same Claude model where there is one" do
    listing @client do
      @agent.update!(model: OTHER)
      @agent.conversation.update!(last_message_at: 1.minute.from_now)
      made = @owner.start_agent("Second client helper", workspace: @client)
      assert_equal GATEWAY, made.model, "Sonnet by the subscription is Sonnet by the gateway"

      made.conversation.update!(last_message_at: 2.minutes.from_now)
      back = @owner.start_agent("Personal again", workspace: @workspace)
      assert_equal OTHER, back.model, "and the other way"

      haiku = @client.agents.create!(Agent.starter("assistant").merge(user: @owner, name: "Haiku helper", model: "anthropic/claude-haiku-5-5"))
      assert_equal "gateway/bedrock/claude-opus-5-5", haiku.model, "no gateway Haiku here, so the gateway's Opus"
    end
  end

  test "someone invited into a client workspace lands there at their first sign-in, with no starter of their own" do
    @agent.destroy! # the starter is free again, as on a new install
    @client.invitations.create!(email: "guest@example.com", inviter: @owner).approve(by: @owner)
    Workspace.make(name: "Shared", owner: @owner).invitations.create!(email: "friend@example.com", inviter: @owner).approve(by: @owner)

    listing @client do
      sign_in_via_ajent(subject: "sub-guest", email: "guest@example.com", name: "Guest")
      guest = User.find_by!(email: "guest@example.com") # tenancy-ok: the person just signed in
      assert_equal guest, signed_in_session&.user
      assert_equal @client.id, session[:workspace_id]
      assert @client.member?(guest)
      assert_not Agent.exists?(user: guest), "no agent off the gateway's line" # tenancy-ok: proves none was made anywhere

      sign_in_via_ajent(subject: "sub-friend", email: "friend@example.com", name: "Friend")
      friend = User.find_by!(email: "friend@example.com") # tenancy-ok: the person just signed in
      assert_empty Agent.where(user: friend), "an ordinary invitation gets none either, and uses its workspace's agents" # tenancy-ok: every agent made for the friend
    end
  end

  test "the New agent form names the model it will start on, never one the workspace can't use" do
    sign_in_via_ajent(subject: "sub-owner", email: "operator@example.com", name: "Owner")
    @agent.update!(model: OTHER)
    @agent.conversation.update!(last_message_at: 1.minute.from_now)
    @client_agent.destroy!
    @client.memberships.find_by!(user: @owner).destroy!

    get new_agent_path
    assert_select ".field__hint", /Uses Claude Sonnet 5.5 \(Claude subscription\), like #{@agent.name}\./

    listing @workspace do
      get new_agent_path
      assert_select ".field__hint", /Uses Claude Sonnet 5.5 \(AI gateway\)\. Change it later/
      assert_select ".field__hint", text: /Claude subscription/, count: 0
    end

    Workspace.make(name: "Second", owner: @owner)
    listing @workspace do
      get new_agent_path
      assert_select ".field__hint", /Uses a model its workspace offers\./
    end
  end

  test "the monthly ceiling and usage count the gateway's spend like any other" do
    @client.update!(self_serve: true)
    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      @client.model_usages.create!(agent: @client_agent, agent_name: @client_agent.name, model: GATEWAY, total_tokens: 1, cost: BigDecimal("20"))
      assert @client.over_monthly_ceiling?
      assert_refused @client_agent
    end
  end

  test "a workspace an admin puts on the gateway's models alone is a client workspace beside the list, and its agents move to the gateway's same model" do
    @client_agent.update!(model: OTHER)
    @client.update!(gateway_only: true)

    assert AiGateway.client?(@client)
    assert_not AiGateway.client?(@workspace)
    assert_equal GATEWAY, @client_agent.reload.model, "Sonnet by the subscription is Sonnet by the gateway"
    assert_allowed @client_agent, gateway: true
    assert_refused @client_agent, gateway: false, because: "gateway_only"
    listing @workspace do
      assert AiGateway.client?(@client), "the list still counts, beside the setting"
      assert AiGateway.client?(@workspace)
    end

    @client.update!(gateway_only: false)
    assert_not AiGateway.client?(@client)
    assert_equal OTHER, @client_agent.reload.model, "and back"
  end

  test "someone invited into a workspace an admin put on the gateway's models lands there at their first sign-in, with no starter" do
    @agent.destroy!
    @client.update!(gateway_only: true)
    @client.invitations.create!(email: "guest@example.com", inviter: @owner).approve(by: @owner)

    assert AiGateway.invited?("guest@example.com")
    assert_not AiGateway.invited?("nobody@example.com")
  end

  test "an admin puts a workspace on the gateway's models alone from the console, and takes it off; no one else can" do
    sign_in_via_ajent
    post subscriptions_gateway_workspaces_path, params: { workspace_id: @client.id }
    assert_redirected_to subscriptions_path
    assert @client.reload.gateway_only?
    delete subscriptions_gateway_workspace_path(@client)
    assert_redirected_to subscriptions_path
    assert_not @client.reload.gateway_only?
  end

  test "a list that isn't workspace ids fails the boot" do
    with_env("GATEWAY__WORKSPACE_IDS" => "12, client") do
      Rails.app.creds.reload
      error = assert_raises(ArgumentError) { Rails.application.config_for(:gateway) }
      assert_match "GATEWAY__WORKSPACE_IDS must be workspace ids", error.message
    end
    with_env("GATEWAY__WORKSPACE_IDS" => " 12, 7 ,12") do
      Rails.app.creds.reload
      assert_equal %w[ 12 7 ], Rails.application.config_for(:gateway)[:workspace_ids]
    end
  end

  private
    def listing(*workspaces, &block)
      with_setting(:gateway, :workspace_ids, workspaces.map { it.id.to_s }, &block)
    end

    def ask(agent, **grants)
      post "/agent/accesses", params: { actorId: agent.user_id.to_s, workspaceId: agent.id.to_s, **grants }, headers: rails_bearer, as: :json
      assert_response :ok
      response.parsed_body
    end

    def assert_allowed(agent, **grants)
      assert_equal true, ask(agent, **grants)["allowed"]
    end

    def assert_refused(agent, because: nil, **grants)
      assert_equal({ "allowed" => false, "refused" => because }.compact, ask(agent, **grants))
    end

    def with_env(values)
      saved = values.keys.index_with { ENV[it] }
      values.each { |key, value| ENV[key] = value }
      yield
    ensure
      saved.each { |key, value| ENV[key] = value }
      Rails.app.creds.reload
    end
end
