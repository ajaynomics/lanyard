require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# The self-serve lines for a self-serve install, her name and support address
# first; elsewhere the standard-install wording.
class Conversation::FailureTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "with no name, the self-serve line starts with Your assistant and names the support address" do
    agent = Agent.new(name: "", workspace: Workspace.new(self_serve: true))
    assert_equal "Your assistant hit a snag. Trying again in a minute.", Conversation::Failure.said(:snag, agent)
    assert_equal "Your assistant didn’t get this message. Send it again in a few minutes. If it still fails, write to #{DurableAssistants.config(:app, :support_address)}.",
      Conversation::Failure.said(:unsent, agent)
  end

  test "an install that isn't self-serve keeps its standard words" do
    agent = Agent.new(name: "Iris", workspace: Workspace.new(self_serve: false))
    assert_equal "Something went wrong, so some messages haven’t gone out yet. Trying again in a minute.",
      Conversation::Failure.said(:snag, agent)
    assert_equal "other", Conversation::Failure.said(:snag, agent, "other")
  end

  # The approved words: her assistant's name as she gave it, "Your assistant" where there is
  # none, and the support address only where the install has one.
  test "a self-serve refusal of her computer names her assistant, and the support address only where one is set" do
    self_serve = Workspace.new(self_serve: true)
    with_setting(:app, :support_address, "help@office.example") do
      assert_equal "myBot’s computer isn’t available. Write to help@office.example for help.",
        Conversation::Failure.refusal("computer_unavailable", self_serve, agent: Agent.new(name: "myBot"))
      assert_equal "Your assistant’s computer isn’t available. Write to help@office.example for help.",
        Conversation::Failure.refusal("computer_unavailable", self_serve)
    end
    [ Conversation::AnswerBack::NO_SUPPORT_ADDRESS, nil ].each do |unset|
      with_setting(:app, :support_address, unset) do
        assert_equal "Susan’s computer isn’t available.", Conversation::Failure.refusal("computer_unavailable", self_serve, agent: Agent.new(name: "Susan"))
        assert_equal "Your assistant’s computer isn’t available.", Conversation::Failure.refusal("computer_unavailable", self_serve, agent: Agent.new(name: ""))
      end
    end
  end

  test "after a colon only the stand-in name starts small: a name she gave keeps its case" do
    self_serve = Workspace.new(self_serve: true)
    with_setting(:app, :support_address, Conversation::AnswerBack::NO_SUPPORT_ADDRESS) do
      assert_equal "your assistant’s computer isn’t available.", Conversation::Failure.refusal("computer_unavailable", self_serve, starts: false)
      assert_equal "myBot’s computer isn’t available.",
        Conversation::Failure.refusal("computer_unavailable", self_serve, agent: Agent.new(name: "myBot"), starts: false)
      assert_equal "Susan’s computer isn’t available.",
        Conversation::Failure.refusal("computer_unavailable", self_serve, agent: Agent.new(name: "Susan"), starts: false)
    end
  end

  test "an ordinary workspace keeps its refusal, whoever the agent" do
    assert_equal Conversation::Failure::REFUSALS.fetch("computer_unavailable"),
      Conversation::Failure.refusal("computer_unavailable", Workspace.new(self_serve: false), agent: Agent.new(name: "myBot"), starts: false)
    assert_nil Conversation::Failure.refusal("unknown_kind", Workspace.new(self_serve: true), agent: Agent.new(name: "myBot"))
  end

  # The approved words, for everyone: only an admin can connect the install's models (SubscriptionsController).
  test "a model the install hasn't connected says so to everyone, and whom to write to when the install names someone" do
    with_setting(:app, :support_address, "help@example.test") do
      assert_equal "Stopped: this model isn’t connected here. Write to help@example.test.", Conversation::Failure.sentence("credential_missing")
    end
    # Unset, config/app.yml gives a placeholder that is no one's (Conversation::AnswerBack.support_address).
    [ "support@example.com", nil, "" ].each do |unset|
      with_setting(:app, :support_address, unset) do
        assert_equal "Stopped: this model isn’t connected here. Ask whoever set up this site to connect it.", Conversation::Failure.sentence("credential_missing")
      end
    end
  end

  # One place picks a kind's line by its reader (Conversation::Failure.line): a notification's recipient, the
  # workspace's owner or a member, reads their own where the kind has one; the thread's status, everyone's.
  test "a kind's line is picked by its reader: the owner's, a member's, else everyone's" do
    owner = create_user(name: "Olive")
    member = create_user(name: "Mara")
    workspace = Workspace.create!(name: "Desk").tap { it.memberships.create!(user: owner, role: "owner") }
    workspace.memberships.create!(user: member, role: "member")
    conversation = Conversation.new(agent: Agent.new(name: "Iris", workspace: workspace))
    with_setting(:app, :support_address, "help@example.test") do
      with_lines(credential_missing: { owner: "the owner’s words.", member: "a member’s words." }) do
        assert_equal "Stopped: the owner’s words.", Conversation::Failure.sentence("credential_missing", conversation, recipient: owner)
        assert_equal "Stopped: a member’s words.", Conversation::Failure.sentence("credential_missing", conversation, recipient: member)
        assert_equal "Stopped: this model isn’t connected here. Write to help@example.test.", Conversation::Failure.sentence("credential_missing", conversation)
      end
      with_lines(credential_missing: { member: "a member’s words." }) do
        assert_equal "Stopped: this model isn’t connected here. Write to help@example.test.",
          Conversation::Failure.sentence("credential_missing", conversation, recipient: owner), "no line of the owner's: everyone's"
      end
    end
    with_setting(:app, :support_address, nil) do
      with_lines(credential_missing: { owner: "the owner’s words." }) do
        assert_equal "Stopped: the owner’s words.", Conversation::Failure.sentence("credential_missing", conversation, recipient: owner),
          "no support address and no owner’s line for that: the owner’s own"
      end
    end
  end

  # The approved words, for a taken agent with no plan of its new owner's: on a Claude model, the thread says where
  # a plan goes and that only the owner can add one; the owner's notice says where, a member's who can. Other models
  # keep today's line until a plan for them can be added on the Models page.
  test "a taken agent with no plan says where one goes on a Claude model, to each reader, and today's line on another" do
    owner, member = create_user(name: "Olive"), create_user(name: "Mara")
    workspace = Workspace.create!(name: "Desk").tap { it.memberships.create!(user: owner, role: "owner") }
    workspace.memberships.create!(user: member, role: "member")
    agent = Agent.new(name: "Iris", workspace: workspace, model: "anthropic/claude-opus-5-5")
    conversation = Conversation.new(agent: agent)
    link = Agent::BasicPlan.link(workspace)
    said = ->(recipient = nil) { Conversation::Failure.sentence("taken_plan_needed", conversation, recipient:) }

    assert_equal "I can’t work until a plan is added on the Models page: #{link} Only the owner can add one.", said.()
    assert_equal "I can’t work until you add your own plan. Add it here: #{link}", said.(owner)
    assert_equal "I can’t work until the owner adds a plan. Only the owner can do that.", said.(member)

    agent.model = "openai-codex/gpt-made-up"
    today = "I can’t work until you add your own plan. Add your Claude subscription or API key: #{link}"
    assert_equal [ today ] * 3, [ said.(), said.(owner), said.(member) ], "it follows the model she has now"
  end

  # For a plan or key of its own the provider turned down (the sidecar's
  # own_credential_rejected): the thread says where the owner fixes it, the Models page of the one in use; the
  # owner's notice sends her to the conversation, a member's says who can fix it.
  test "a plan or key of its own the provider turned down says where the owner fixes it, to each reader" do
    owner, member = create_user(name: "Olive"), create_user(name: "Mara")
    agent = owner.agents.first.tap { it.update_columns(model: "anthropic/claude-opus-5-5") }
    workspace = agent.workspace.tap { it.memberships.create!(user: member, role: "member") }
    conversation = Conversation.new(agent: agent)
    routes, url = Rails.application.routes.url_helpers, DurableAssistants.config(:app, :url).to_s
    said = ->(recipient = nil) { Conversation::Failure.sentence("own_credential_rejected", conversation, recipient:) }
    thread = ->(path) { "Stopped: the provider turned down the plan or key this assistant uses, or it doesn’t cover this model. " \
      "The owner can fix it on the Models page: #{URI.join(url, path)}" }

    assert_equal "Stopped: your plan or key was turned down. Open the conversation to fix it.", said.(owner)
    assert_equal "Stopped: this assistant’s plan or key was turned down. Only the owner can fix it.", said.(member)
    assert_equal thread.(routes.workspace_credentials_path(workspace)), said.(), "no plan or key of its own found: its workspace's"

    key = { "key" => "sk-ant-api03-#{"a" * 40}" }
    agent.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: key)
    assert_equal thread.(routes.agent_section_path(agent, :credentials, only_path: true)), said.(), "its own: its own page"
    workspace.update_columns(self_serve: true)
    assert_equal thread.(routes.workspace_credentials_path(workspace)), said.(), "a self-serve agent has no page of its own"
    workspace.update_columns(self_serve: false)
    agent.credentials.destroy_all
    owner.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: key)
    assert_equal thread.(routes.workspace_credentials_path(workspace)), said.(), "a person's own: her workspace's"
  end

  private
    # Extra lines for a kind, for one block, as config/locales/en.yml would give them.
    def with_lines(lines)
      I18n.backend.store_translations(:en, failure: lines)
      yield
    ensure
      I18n.reload!
    end
end
