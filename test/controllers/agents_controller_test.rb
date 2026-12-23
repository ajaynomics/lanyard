require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class AgentsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
  end
  teardown { remove_sidecar_settings }

  # What the sidecar's GET /v1/models answers: pi-ai's facts per model, and the
  # subscriptions signed in now.
  def stub_catalogue(*models, signed_in: %w[ anthropic anthropic-api openai-codex ])
    stub_request(:get, "#{SIDECAR}/v1/models").with(headers: { "Authorization" => "Bearer #{SIDECAR_TOKEN}" })
      .to_return(body: { models: models, signedIn: signed_in }.to_json)
  end

  SOL = { id: "openai-codex/gpt-6.1-sol", name: "GPT-6.1 Sol", thinkingLevels: %w[ low medium high ] }.freeze
  SONNET = { id: "anthropic/claude-sonnet-5-5", name: "Claude Sonnet 5.5", thinkingLevels: %w[ low medium high ] }.freeze

  # New agent's address field is the agent's own part, with its person's .handle@
  # fixed beside it, where its address is under the handle (Agent#address_under_handle?); its name alone is never saved.
  test "in a self-serve workspace New agent shows the fixed .handle@ and saves the address under it" do
    owner = @agent.user.tap { it.update!(username: "maya") }
    owner.personal_workspace.update!(self_serve: true)
    with_setting(:app, :self_serve_agent_limit, 5) do
      with_setting(:mail, :domain, "agents.example") { with_setting(:mail, :smtp_address, "smtp.agents.example") { new_agent_under_handle(owner) } }
    end
  end

  def new_agent_under_handle(owner)
    get new_agent_path
    assert_select ".address-field__domain", text: ".maya@agents.example"

    %w[ support jane ].each do |bare|
      post agents_path, params: { agent: { name: "#{bare.capitalize} desk", email_name: bare } }
      assert_response :see_other
      assert_equal "#{bare}.maya", owner.agents.find_by!(name: "#{bare.capitalize} desk").email_name
    end

    post agents_path, params: { agent: { name: "Bad desk", email_name: "two words" } }
    assert_response :unprocessable_entity
    assert_select "input[name='agent[email_name]'][value='two words']"
    assert_select ".field__error", /may have only lowercase letters/
  end

  test "a name makes a new agent from the starter and opens its thread" do
    get new_agent_path
    assert_select "form[action=?] input[name='agent[name]']", agents_path

    assert_difference -> { @agent.user.agents.count } do
      post agents_path, params: { agent: { name: "  Garden   planner " } }
    end

    agent = @agent.user.agents.order(:id).last
    assert_redirected_to conversation_path(agent.conversation)
    assert_response :see_other
    assert_equal "Garden planner", agent.name
    assert_equal @agent.instructions.sub("You are Assistant,", "You are Garden planner,"), agent.instructions
    assert_equal @agent.tool_names, agent.tool_names
    assert_nil agent.conversation.durable_id
  end

  test "a self-serve workspace at its agent limit refuses New agent on a page saying how to get one; blank or ordinary is unlimited" do
    workspace = @agent.workspace
    workspace.update!(self_serve: true)
    assert_difference -> { workspace.agents.count } do
      post agents_path, params: { agent: { name: "Unlimited helper" } }
    end

    # The test install's operator is an admin, who has no limit.
    with_setting(:access, :admins, []) do
      with_setting(:app, :self_serve_agent_limit, 2) do
        assert_no_difference -> { Agent.count } do # tenancy-ok: counts every agent, to show none was made anywhere
          post agents_path, params: { agent: { name: "One too many" } }
        end
        assert_response :forbidden
        assert_select "h1", I18n.t("agents.limit.heading")

        workspace.agents.find_by!(name: "Unlimited helper").destroy!
        assert_difference -> { workspace.agents.count } do
          post agents_path, params: { agent: { name: "Room again" } }
        end

        workspace.update!(self_serve: false)
        assert_difference -> { workspace.agents.count } do
          post agents_path, params: { agent: { name: "Ordinary helper" } }
        end
      end
    end
  end

  test "New agent shows the address the name would get, numbered past one taken, and says who can change the address" do
    with_setting(:mail, :domain, "agents.example") do
      with_setting(:mail, :smtp_address, "smtp.agents.example") do
        get new_agent_path
        assert_select "turbo-frame#agent_address #agent_address_hint", text: /Only its workspace’s owner can change its address later/

        get agents_address_path(name: "  Garden   planner ")
        assert_select "turbo-frame#agent_address strong", "garden-planner@agents.example"
        assert_select "#agent_address_hint", text: /Only its workspace’s owner can change its address later/

        get agents_address_path(name: "Assistant")
        assert_select "turbo-frame#agent_address strong", "assistant-2@agents.example"

        post agents_path, params: { agent: { name: "Garden planner" } }
        assert_equal "garden-planner@agents.example", @agent.user.agents.order(:id).last.email_address
      end
    end

    get agents_address_path(name: "Garden planner")
    assert_select "turbo-frame#agent_address strong", count: 0
  end

  test "addresses are kept from Cloudflare's hiding, on the page and in a frame fetched after it" do
    with_setting(:mail, :domain, "agents.example") do
      with_setting(:mail, :smtp_address, "smtp.agents.example") do
        get agent_path(@agent)
        assert_email_off "#{@agent.email_name}@agents.example"

        get agents_address_path(name: "Garden planner"), headers: { "Turbo-Frame" => "agent_address" }
        assert_email_off "garden-planner@agents.example"
      end
    end
  end

  test "a chosen address is kept as typed, lowercased; a taken or malformed one is refused with the form kept" do
    with_setting(:mail, :domain, "agents.example") do
      with_setting(:mail, :smtp_address, "smtp.agents.example") do
        post agents_path, params: { agent: { name: "Jordan Reyes", email_name: " Jordan@ " } }
        assert_equal "jordan@agents.example", @agent.user.agents.order(:id).last.email_address

        assert_no_difference -> { @agent.user.agents.count } do
          post agents_path, params: { agent: { name: "Jordan Two", email_name: "jordan" } }
          assert_response :unprocessable_entity
          assert_select "input[name='agent[email_name]'][value=jordan]"

          post agents_path, params: { agent: { name: "Jordan Three", email_name: "jordan reyes" } }
          assert_response :unprocessable_entity
        end

        get agents_address_path(name: "Jordan Two", email_name: "jordan")
        assert_select "#agent_address_hint .field__error", "That address is another agent’s."
        get agents_address_path(name: "Jordan Two", email_name: "Me nu")
        assert_select "#agent_address_hint .field__error", /only lowercase letters/
      end
    end
  end

  test "New agent says which model it will use, and whose" do
    stub_catalogue({ id: "anthropic/claude-sonnet-5-5", name: "Claude Sonnet 5.5", thinkingLevels: %w[ low medium high ] })
    @agent.update!(model: "anthropic/claude-sonnet-5-5")
    get new_agent_path
    assert_select ".field__hint", text: /Uses Claude Sonnet 5\.5 \(Claude subscription\), like Assistant\./
  end

  test "a purpose, if given, starts the new agent's instructions after the starter's" do
    post agents_path, params: { agent: { name: "Travel", purpose: "Plans our trips.\n" } }

    agent = @agent.user.agents.order(:id).last
    assert_equal "#{@agent.instructions.sub("You are Assistant,", "You are Travel,")}\n\n## Your purpose\n\nPlans our trips.", agent.instructions
  end

  test "a title is given at New agent, shown under the name in both lists and in settings, changed in settings, and told to the agent apart from its name" do
    get new_agent_path
    assert_select "input[name='agent[title]']"
    post agents_path, params: { agent: { name: "Avery Reyes", title: "  Chief of   Staff " } }
    avery = @agent.user.agents.find_by!(name: "Avery Reyes")
    assert_equal "Chief of Staff", avery.title

    get conversations_path
    assert_select "##{dom_id(avery, :card)} .agent-card__role", text: "Chief of Staff"
    get conversations_path(lens: "list")
    assert_select "#conversations .conversation-row__name", text: "Avery Reyes"
    assert_select "#conversations .conversation-row__name + .conversation-row__time + .conversation-row__title", text: "Chief of Staff"
    get conversation_path(avery.conversation)
    assert_select ".chat-sidebar .conversation-row__name", text: "Avery Reyes"
    assert_select ".chat-sidebar .conversation-row__name + .conversation-row__time + .conversation-row__title", text: "Chief of Staff"
    get agent_path(avery)
    assert_select ".settings__heading .settings__title", text: "Chief of Staff"

    assert_match(/\AYour name is Avery Reyes\. Neither can be changed\.\n\nYour title is Chief of Staff\.\n\n/, avery.conversation.definition[:instructions])
    patch agent_path(avery), params: { agent: { title: "x" * 61 } }
    assert_equal "Chief of Staff", avery.reload.title
    patch agent_path(avery), params: { agent: { title: " " } }
    assert_nil avery.reload.title
    assert_match(/\AYour name is Avery Reyes\. Neither can be changed\.\n\n(?!Your title)/, avery.conversation.reload.definition[:instructions])
    get conversations_path
    assert_select "#conversations .conversation-row__name", text: "Avery Reyes"
  end

  test "with email, the settings rename the agent and show its address, which a rename leaves alone" do
    with_setting(:mail, :domain, "agents.example") do
      with_setting(:mail, :smtp_address, "smtp.agents.example") do
        get agent_path(@agent)
        assert_select "#agent_identity input[name='agent[name]'][value='Assistant']"
        assert_select "#agent_identity #agent_email_address input[name='agent[email_name]'][value='assistant']"
        assert_select "#agent_identity", text: /Only its workspace’s owner changes the address/

        patch agent_path(@agent), params: { agent: { name: "  Sam ", email_name: "helper", time_zone: "UTC" } }
        assert_equal [ "Sam", "assistant@agents.example", "UTC" ], @agent.reload.then { [ it.name, it.email_address, it.time_zone ] }

        @agent.user.start_agent("Travel")
        patch agent_path(@agent), params: { agent: { name: "Travel" } }
        assert_response :unprocessable_entity
        assert_select "#agent_name_error", "Name is another agent’s"
        assert_equal "Sam", @agent.reload.name
      end
    end
  end

  test "deleting an agent needs its name typed, and warns what goes with it" do
    @agent.create_computer!(provider: "sprites", state: "on")
    with_setting(:mail, :domain, "agents.example") do
      with_setting(:mail, :smtp_address, "smtp.agents.example") do
        get agent_path(@agent)
        assert_select "#delete_agent", text: /assistant@agents\.example, stops working/
        assert_select "#delete_agent", text: /Its computer and everything on it are deleted/
        assert_select "#delete_agent label", "Type Assistant to confirm"
      end
    end

    assert_no_difference -> { Agent.count } do # tenancy-ok: counting what was deleted
      delete agent_path(@agent), params: { confirm_name: "assistant" }
    end
    assert_response :unprocessable_entity
    assert_select "#confirm_name_error", "Type Assistant exactly to delete it."

    theirs = create_user(name: "Mallory").agents.sole
    delete agent_path(theirs), params: { confirm_name: theirs.name }
    assert_response :not_found

    delete agent_path(@agent), params: { confirm_name: " Assistant " }
    assert_redirected_to root_path
    assert_not Agent.exists?(@agent.id) # tenancy-ok: proving it is gone
    assert Agent.exists?(theirs.id) # tenancy-ok: and theirs is not
  end

  test "a blank name is refused at the field, keeping what was typed" do
    assert_no_difference -> { Agent.count } do # tenancy-ok: counts every agent to prove none was made
      post agents_path, params: { agent: { name: " ", purpose: "Plans trips." } }
    end

    assert_response :unprocessable_entity
    assert_select "input#agent_name[aria-invalid=true][aria-describedby~=agent_name_error]"
    assert_select "p.field__error#agent_name_error", "Name can’t be blank"
    assert_select "textarea#agent_purpose", "Plans trips."
  end

  test "a new agent is its maker's alone" do
    post agents_path, params: { agent: { name: "Private" } }
    agent = @agent.user.agents.find_by!(name: "Private")

    sign_in_via_ajent(subject: "member", email: "member@example.com")
    get agent_path(agent)
    assert_response :not_found
    get conversation_path(agent.conversation)
    assert_response :not_found
    get conversations_path
    assert_select "a", text: "Private", count: 0
  end

  test "the settings offer the allowed models the sidecar can run, each with its own thinking levels" do
    stub_catalogue({ id: "local/stand-in", name: "Local stand-in (no AI)", thinkingLevels: %w[ off minimal low medium high ], images: false, contextWindow: 200_000 },
      { id: "openai-codex/gpt-6.1-sol", name: "GPT-6.1 Sol", thinkingLevels: %w[ minimal low medium high xhigh max ], images: true, contextWindow: 500_000 },
      { id: "openai-codex/gpt-6-luna", name: "GPT-6 Luna", thinkingLevels: %w[ off low ], images: true, contextWindow: 272_000 })
    get agent_path(@agent)

    assert_select "select[name='agent[model]'] option", 2, "only allowed models the sidecar runs"
    assert_select "select[name='agent[model]'] option[value='openai-codex/gpt-6.1-sol']", "GPT-6.1 Sol · Subscription"
    assert_select "form[data-controller~=autosave][data-action='change->autosave#save']"
    sol = css_select("option[value='openai-codex/gpt-6.1-sol']").first
    assert_equal [ [ "Minimal", "minimal" ], [ "Low", "low" ], [ "Medium", "medium" ], [ "High", "high" ], [ "Extra high", "xhigh" ], [ "Maximum", "max" ] ],
      JSON.parse(sol["data-thinking-levels"])
    assert_select "select[name='agent[thinking_level]'] option", 5, "the current model's levels"
    assert_select "select[name='agent[thinking_level]'] option[selected][value=#{@agent.thinking_level}]"
    assert_select "[data-controller~=thinking-levels] select[data-action='thinking-levels#offer']"
  end

  test "an agent may choose its own Claude account where the install has several, and only one of those" do
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
    get agent_path(@agent)
    assert_select "select[name='agent[claude_route]']", count: 0

    Rails.application.config.x.pi_durable = Rails.application.config.x.pi_durable.merge(claude_routes: [ "main", "owner@example.test" ])
    get agent_path(@agent)
    assert_equal [ "", "main", "owner@example.test" ], css_select("select[name='agent[claude_route]'] option").map { it["value"].to_s }
    assert_select "select[name='agent[claude_route]'] option[value='']", "The install’s order"
    assert_select "select[name='agent[claude_route]'] option[value='owner@example.test']", "owner@example.test"
    assert_no_match %r{/srv/lending}, response.body
    assert_select "#agent_claude_route_dropped", count: 0

    patch agent_path(@agent), params: { agent: { claude_route: "owner@example.test" } }
    assert_equal "owner@example.test", @agent.reload.claude_route
    get agent_path(@agent)
    assert_select "select[name='agent[claude_route]'] option[selected][value='owner@example.test']", "owner@example.test"
    patch agent_path(@agent), params: { agent: { claude_route: "elsewhere" } }
    assert_equal "owner@example.test", @agent.reload.claude_route
    patch agent_path(@agent), params: { agent: { claude_route: "" } }
    assert_nil @agent.reload.claude_route

    @agent.update_columns(claude_route: "retired")
    get agent_path(@agent)
    assert_select "select[name='agent[claude_route]'] option[selected][value=retired]"
    assert_select "#agent_claude_route_dropped", /retired is no longer one of this server’s Claude accounts/
  end

  test "with the sidecar unreachable, only models with a local setup are offered with every level, and sidecar-managed providers are hidden" do
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
    get agent_path(@agent)

    assert_response :success
    assert_select "select[name='agent[model]'] option", 1, "only local/stand-in needs no setup"
    assert_select "select[name='agent[model]'] option[value='local/stand-in']"
    assert_select "select[name='agent[model]'] option[value^='gateway/']", 0, "not a client workspace (AiGateway)"
    assert_select "select[name='agent[model]'] option[value^='anthropic/']", 0
    assert_select "select[name='agent[model]'] option[value^='openai-codex/']", 0
    assert_select "select[name='agent[model]'] option[value^='openai-chatgpt/']", 0

    @agent.workspace.credentials.create!(kind: "claude_sub", name: "Claude sign-in",
      secret: { "key" => "sk-ant-oat01-#{"a" * 40}" })
    get agent_path(@agent)

    assert_response :success
    assert_select "select[name='agent[model]'] option[value='anthropic/claude-sonnet-5-5']", "Claude Sonnet 5.5 · Subscription", "named in words, not by its route"
    assert_select "select[name='agent[thinking_level]'] option", Agent::THINKING_LEVELS.size
  end

  test "saving a level the model supports keeps it" do
    patch agent_path(@agent), params: { agent: { model: "openai-codex/gpt-6.1-sol", thinking_level: "xhigh" } }
    assert_redirected_to agent_path(@agent)
    assert_equal "xhigh", @agent.reload.thinking_level
    assert_equal "xhigh", @agent.conversation.definition[:thinkingLevel]
  end

  test "abilities are switched in the agent's Tools, each with a plain sentence" do
    get agent_tools_path(@agent)
    assert_select "input[type=checkbox][role=switch][name=on][checked]", 4 + @agent.tool_names.size + Tool::Catalog::CANVAS.size
    assert_select "label", text: /Helpers\s*Hands a self-contained piece of work/
    assert_select "label", text: /Checklist\s*Shows a short checklist of its steps while it works\./

    patch agent_tool_path(@agent, "steps"), params: { on: "0" }
    assert_equal %w[ codemode subagents web_search ], @agent.reload.capabilities
    patch agent_tool_path(@agent, "steps"), params: { on: "1" }
    assert_equal %w[ codemode subagents web_search steps ], @agent.reload.capabilities

    %w[ codemode subagents steps ].each { patch agent_tool_path(@agent, it), params: { on: "0" } }
    assert_redirected_to agent_tools_path(@agent)
    assert_equal %w[ web_search ], @agent.reload.capabilities

    patch agent_tool_path(@agent, "web_search"), params: { on: "0" }
    assert_equal [], @agent.reload.capabilities
    patch agent_tool_path(@agent, "web_search"), params: { on: "1" }
    assert_equal %w[ web_search ], @agent.reload.capabilities
    patch agent_tool_path(@agent, "change_yourself"), params: { on: "0" }
    assert_response :not_found
  end

  test "/model reads loosely: one match switches, several are listed with who pays, none lists what there is" do
    stub_catalogue({ id: "anthropic/claude-haiku-5-5", name: "Claude Haiku 5.5", thinkingLevels: %w[ low medium ] },
      { id: "anthropic-api/claude-haiku-5-5", name: "Claude Haiku 5.5", thinkingLevels: %w[ low medium ] },
      { id: "openai-codex/gpt-6.1-sol", name: "GPT-6.1 Sol", thinkingLevels: %w[ low medium ] })
    conversation = create_conversation(@agent)
    back = { "Referer" => conversation_url(conversation) }
    models = %w[ anthropic/claude-haiku-5-5 anthropic-api/claude-haiku-5-5 openai-codex/gpt-6.1-sol ]

    with_setting(:pi_durable, :models, models) do
      patch agent_path(@agent), params: { command: "model", agent: { model: "haiku" } }, headers: back
      assert_redirected_to conversation_url(conversation)
      assert_equal "That could be Claude Haiku 5.5 on the Claude subscription (anthropic/claude-haiku-5-5) or " \
        "Claude Haiku 5.5 on the Anthropic API key (anthropic-api/claude-haiku-5-5). Type more of the one you want.", flash[:alert]
      assert_not_equal "anthropic/claude-haiku-5-5", @agent.reload.model

      patch agent_path(@agent), params: { command: "model", agent: { model: "API/claude-haiku" } }, headers: back
      assert_equal "anthropic-api/claude-haiku-5-5", @agent.reload.model
      assert_equal "Saved. Assistant uses Claude Haiku 5.5 (Anthropic API key) from the next message.", flash[:notice]

      patch agent_path(@agent), params: { command: "model", agent: { model: "Sol" } }, headers: back
      assert_equal "openai-codex/gpt-6.1-sol", @agent.reload.model, "by its name, whatever the case"

      patch agent_path(@agent), params: { command: "model", agent: { model: "cla" } }, headers: back
      assert_match(/\AThat could be Claude Haiku/, flash[:alert])

      patch agent_path(@agent), params: { command: "model", agent: { model: "gemini" } }, headers: back
      assert_redirected_to conversation_url(conversation)
      assert_equal "No model matches that name. You can choose Claude Haiku 5.5 on the Claude subscription (anthropic/claude-haiku-5-5), " \
        "Claude Haiku 5.5 on the Anthropic API key (anthropic-api/claude-haiku-5-5), or GPT-6.1 Sol on the ChatGPT subscription (openai-codex/gpt-6.1-sol).", flash[:alert]
      assert_equal "openai-codex/gpt-6.1-sol", @agent.reload.model
    end
  end

  # A message that began with /model went whole as the model's name; the alert
  # repeated it, and the session cookie overflowed into a 500 (live, 20 Nov).
  test "/model never repeats what was typed, so a long one is refused plainly, not a 500" do
    stub_catalogue({ id: "openai-codex/gpt-6.1-sol", name: "GPT-6.1 Sol", thinkingLevels: %w[ low medium ] })
    typed = "openai-codex/gpt-6.1-sol\n\n#{"Please read the whole of this and then answer it. " * 120}"
    before = @agent.model

    with_setting(:pi_durable, :models, [ @agent.model, "openai-codex/gpt-6.1-sol" ]) do
      patch agent_path(@agent), params: { command: "model", agent: { model: typed } }, headers: { "Referer" => agent_url(@agent) }
    end
    assert_redirected_to agent_url(@agent)
    assert_match(/\ANo model matches that name\./, flash[:alert])
    assert_not_includes flash[:alert], "Please read"
    assert_equal before, @agent.reload.model
  end

  test "/model that matches one model but cannot save says why, not that nothing matched" do
    stub_catalogue({ id: "openai-codex/gpt-6.1-sol", name: "GPT-6.1 Sol", thinkingLevels: %w[ low medium ] })
    @agent.update_column(:time_zone, "Atlantis")

    with_setting(:pi_durable, :models, [ @agent.model, "openai-codex/gpt-6.1-sol" ]) do
      patch agent_path(@agent), params: { command: "model", agent: { model: "Sol" } }, headers: { "Referer" => agent_url(@agent) }
    end
    assert_equal "Time zone is not included in the list", flash[:alert]
    assert_not_equal "openai-codex/gpt-6.1-sol", @agent.reload.model
  end

  test "ChatGPT's models are offered only once its subscription is signed in, in the menus and to /model" do
    stub_catalogue(SONNET, SOL, signed_in: %w[ anthropic ])
    conversation = create_conversation(@agent)
    with_setting(:pi_durable, :models, [ SONNET[:id], SOL[:id] ]) do
      get agent_path(@agent)
      assert_select "select[name='agent[model]'] option[value='#{SONNET[:id]}']"
      assert_select "select[name='agent[model]'] option[value='#{SOL[:id]}']", 0
      get conversation_path(conversation)
      assert_select "#command_menu li[data-command=model][data-name='#{SONNET[:id]}']"
      assert_select "#command_menu li[data-command=model][data-name='#{SOL[:id]}']", 0

      patch agent_path(@agent), params: { command: "model", agent: { model: "sol" } }, headers: { "Referer" => conversation_url(conversation) }
      assert_equal "No model matches that name. You can choose Claude Sonnet 5.5 on the Claude subscription (#{SONNET[:id]}).", flash[:alert]
      assert_not_equal SOL[:id], @agent.reload.model

      stub_catalogue(SONNET, SOL, signed_in: %w[ anthropic ])
      get agent_path(@agent)
      assert_select "select[name='agent[model]'] option[value='#{SOL[:id]}']", 0, "Claude's sign-in is not ChatGPT's"

      stub_catalogue(SONNET, SOL)
      get agent_path(@agent)
      assert_select "select[name='agent[model]'] option[value='#{SOL[:id]}']", "GPT-6.1 Sol · Subscription"
      patch agent_path(@agent), params: { command: "model", agent: { model: "sol" } }, headers: { "Referer" => conversation_url(conversation) }
      assert_equal SOL[:id], @agent.reload.model
    end
  end

  test "a borrowed ChatGPT sign-in's models are offered only while the loan works, as the subscription's" do
    borrowed = { id: "openai-chatgpt/gpt-6.1-sol", name: "GPT-6.1 Sol", thinkingLevels: %w[ low medium high ] }
    stub_catalogue(SONNET, borrowed, signed_in: %w[ anthropic ])
    conversation = create_conversation(@agent)
    with_setting(:pi_durable, :models, [ SONNET[:id], borrowed[:id] ]) do
      get agent_path(@agent)
      assert_select "select[name='agent[model]'] option[value='#{borrowed[:id]}']", 0, "the lender is down or signed out"
      get conversation_path(conversation)
      assert_select "#command_menu li[data-command=model][data-name='#{borrowed[:id]}']", 0

      stub_catalogue(SONNET, borrowed, signed_in: %w[ anthropic openai-codex ])
      get agent_path(@agent)
      assert_select "select[name='agent[model]'] option[value='#{borrowed[:id]}']", 0, "the Codex sign-in is not the borrowed one"

      stub_catalogue(SONNET, borrowed, signed_in: %w[ anthropic openai-chatgpt ])
      get agent_path(@agent)
      assert_select "select[name='agent[model]'] option[value='#{borrowed[:id]}']", "GPT-6.1 Sol · Subscription"
      patch agent_path(@agent), params: { command: "model", agent: { model: "sol" } }, headers: { "Referer" => conversation_url(conversation) }
      assert_equal "Saved. #{@agent.name} uses GPT-6.1 Sol (ChatGPT subscription) from the next message.", flash[:notice]
      assert_equal borrowed[:id], @agent.reload.model
    end
  end

  test "an agent already on a ChatGPT model keeps it while nobody is signed in, and saving its settings doesn't change it" do
    stub_catalogue(SONNET, SOL, signed_in: %w[ anthropic ])
    @agent.update!(model: SOL[:id])
    with_setting(:pi_durable, :models, [ SONNET[:id], SOL[:id] ]) do
      get agent_path(@agent)
      assert_select "select[name='agent[model]'] option[selected][value='#{SOL[:id]}']", "GPT-6.1 Sol · Subscription"
      get conversation_path(create_conversation(@agent))
      assert_select "#command_menu li[data-command=model][data-name='#{SOL[:id]}']", 1, "its own model is still named"

      patch agent_path(@agent), params: { agent: { model: SOL[:id], title: "Travel" } }
      assert_equal [ SOL[:id], "Travel" ], @agent.reload.slice(:model, :title).values
    end
  end

  test "an agent on a model taken off the allow-list keeps it and runs on it, and it can't be chosen anew" do
    gone = { id: "openai-codex/gpt-6-sol", name: "GPT-6 Sol", thinkingLevels: %w[ low medium ] }
    stub_catalogue(SONNET, SOL, gone)
    @agent.update!(model: SOL[:id])
    @agent.update_column(:model, gone[:id])

    with_setting(:pi_durable, :models, [ SONNET[:id], SOL[:id] ]) do
      get agent_path(@agent)
      assert_select "select[name='agent[model]'] option[selected][value='#{gone[:id]}']", "GPT-6 Sol · Subscription", "shown as what it has"
      assert_select "select[name='agent[thinking_level]'] option", 2, "with its own levels"

      patch agent_path(@agent), params: { agent: { model: gone[:id], title: "Travel" } }
      assert_equal [ gone[:id], "Travel" ], @agent.reload.slice(:model, :title).values
      assert_equal gone[:id], create_conversation(@agent).definition[:model], "the sidecar is still asked for it"

      patch agent_path(@agent), params: { agent: { model: SOL[:id] } }
      assert_equal SOL[:id], @agent.reload.model
      patch agent_path(@agent), params: { agent: { model: gone[:id] } }
      assert_equal SOL[:id], @agent.reload.model, "once changed, it can't be chosen again"
      get agent_path(@agent)
      assert_select "select[name='agent[model]'] option[value='#{gone[:id]}']", 0
    end
  end

  test "an agent's page is at its person's username and its handle; the old address and a left username send there for good" do
    @agent.user.update!(username: "maya")
    address = "/maya/agents/#{@agent.handle}"

    get address
    assert_response :success
    assert_select "h1", @agent.name
    assert_select ".settings-nav a[href=?]", address, minimum: 1, message: "the sidebar links to it there"

    get agent_path(@agent)
    assert_response :moved_permanently
    assert_redirected_to address

    @agent.user.update!(username: "maya-k")
    get address
    assert_response :moved_permanently
    assert_redirected_to "/maya-k/agents/#{@agent.handle}"

    get "/maya-k/agents/nobody"
    assert_response :not_found
  end

  test "her card on home links to her page at her address" do
    @agent.user.update!(username: "maya")
    get root_path
    assert_select "##{dom_id(@agent, :home)} a[href=?]", "/maya/agents/#{@agent.handle}", text: @agent.name
  end

  test "before its person has a username, an agent's page stays at its id" do
    assert_nil @agent.user.username
    get agent_path(@agent)
    assert_response :success
  end

  test "a member of its workspace opens it at its address; someone outside it, or naming another person, finds nothing" do
    owner = @agent.user.tap { it.update!(username: "maya") }
    shared = Workspace.create!(name: "Shop").tap { it.memberships.create!(user: owner, role: "owner") }
    agent = owner.start_agent("Ada", workspace: shared)

    sign_in_via_ajent(subject: "member", email: "member@example.com")
    member = User.find_by!(oidc_sub: "member").tap { it.update!(username: "sam") } # tenancy-ok: the person this test signed in
    shared.memberships.create!(user: member, role: "member")
    get "/maya/agents/#{agent.handle}"
    assert_response :success
    get "/sam/agents/#{agent.handle}"
    assert_response :not_found, "Sam did not make her"
    get "/maya/agents/#{@agent.handle}"
    assert_response :not_found, "Maya's own workspace is not Sam's"
  end

  private
    def assert_email_off(address)
      shown = response.body.index(address)
      assert shown, "#{address} is on the page"
      assert_operator response.body.rindex("<!--email_off-->", shown) || -1, :>, response.body.rindex("<!--/email_off-->", shown) || -1
      assert response.body.index("<!--/email_off-->", shown), "the region is closed after #{address}"
    end

  test "the owner switches AI assistant into its email signature from its Settings; it starts off" do
    get agent_path(@agent)
    assert_select "#agent_signature label", text: /Add “AI assistant” to her email signature/
    assert_select "#agent_signature", text: /Off unless you turn it on\./
    assert_select "#agent_signature form[action=?] input[role=switch][name='agent[ai_assistant_signature]']", agent_path(@agent)
    assert_select "#agent_signature input[name='agent[ai_assistant_signature]'][checked]", count: 0

    patch agent_path(@agent), params: { agent: { ai_assistant_signature: "1" } }
    assert_response :see_other
    assert @agent.reload.ai_assistant_signature?
    get agent_path(@agent)
    assert_select "#agent_signature input[name='agent[ai_assistant_signature]'][checked]"

    patch agent_path(@agent), params: { agent: { ai_assistant_signature: "0" } }
    assert_not @agent.reload.ai_assistant_signature?
  end
end
