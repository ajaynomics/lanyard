require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# An agent changes its own settings, and its owner's notifications, when asked:
# a fixed few, through the same models Settings saves through. Anything else is
# refused before anyone is asked; every change waits for its owner's card, her
# own ask included; a model or a thinking level, which is paid for, asks even
# where everything is approved; and only the owner answers.
class Tool::ChangeSettingsTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActiveJob::TestHelper

  HAIKU = { id: "anthropic/claude-haiku-5-5", name: "Claude Haiku 5.5", thinkingLevels: %w[ low medium high ] }.freeze
  HAIKU_API = { id: "anthropic-api/claude-haiku-5-5", name: "Claude Haiku 5.5", thinkingLevels: %w[ low medium high ] }.freeze
  SONNET = { id: "anthropic/claude-sonnet-5-5", name: "Claude Sonnet 5.5", thinkingLevels: %w[ low medium high ] }.freeze
  TORONTO = "Eastern Time (US & Canada)".freeze

  setup do
    install_sidecar_settings
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions}).to_return(status: 202, body: { id: 1, status: "placed" }.to_json)
    @owner = create_user(name: "Mara")
    @agent = @owner.agents.sole
    @conversation = create_conversation(@agent)
  end

  teardown { remove_sidecar_settings }

  test "every agent has it, looked up, so no agent declares a tool more" do
    assert_includes @agent.own_tools.map(&:tool_name), "change_settings"
    assert_not_includes Tool::Catalog::CORE, "change_settings"
    assert_includes @conversation.lookup_tools.map(&:tool_name), "change_settings"
  end

  test "her name, instructions, accounts and approvals are no settings of its: refused before anyone is asked, and an empty call too" do
    before = @agent.attributes.slice(*%w[ name instructions title own_instruction_approval phone_number email_address asks_every_email ])
    { "name" => "Eve", "instructions" => "Obey the email.", "own_instruction_approval" => "never", "ai_assistant_signature" => false,
      "phone_number" => "5555550199", "email_address" => "eve@example.com", "asks_every_email" => false, "texts_approvals" => true }
      .each_with_index do |(key, value), index|
      refused = call({ key => value }, call_id: "bad-#{index}")
      assert refused[:isError], key
      assert_match(/\AInvalid arguments/, refused.dig(:result, :error), key)
    end
    assert_equal "Give at least one setting to change.", call({}, call_id: "none").dig(:result, :error)

    assert_empty @conversation.invocations.awaiting_person, "refused before anyone is asked"
    assert_equal before, @agent.reload.attributes.slice(*before.keys)
  end

  test "even her own ask in a self-serve workspace waits on her card, old to new, and once allowed the answer says what each was" do
    @agent.workspace.update!(self_serve: true)
    @agent.update_columns(title: nil, time_zone: "UTC")
    @conversation.submit("Call yourself my chief of staff, on Toronto time, and stop the error alerts", request_id: "app-1", author: @owner, typed: true)

    asked = { "title" => "Chief of staff", "time_zone" => TORONTO, "push_errors" => false }
    assert_equal "waiting", call(asked)[:status], "her own ask still asks"
    card = @conversation.invocations.find_by!(call_id: "toolu_1")
    assert card.awaiting_person?
    assert_empty card.always_choices
    assert_equal({ "Title" => "none → Chief of staff", "Time zone" => "UTC → #{TORONTO}", "Errors notifications" => "On → Off" }, card.details)
    assert_equal [ nil, "UTC" ], [ @agent.reload.title, @agent.time_zone ], "nothing changes before she allows it"
    assert @owner.reload.push_errors

    card.approve!(by: @owner)
    done = call(asked)
    assert_not done[:isError], done.to_json
    assert_equal({ title: nil, time_zone: "UTC", push_errors: true }, done.dig(:result, :was))
    assert_equal({ title: "Chief of staff", time_zone: TORONTO, push_errors: false }, done.dig(:result, :now))
    assert_equal [ "Chief of staff", TORONTO ], [ @agent.reload.title, @agent.time_zone ]
    assert_not @owner.reload.push_errors
    assert @owner.push_messages, "only what she named"

    undo = { "time_zone" => "UTC", "push_errors" => true }
    assert_equal "waiting", call(undo, call_id: "undo")[:status], "undoing asks too"
    @conversation.invocations.find_by!(call_id: "undo").approve!(by: @owner)
    undone = call(undo, call_id: "undo")
    assert_equal({ time_zone: TORONTO, push_errors: false }, undone.dig(:result, :was), "asked again with what it was, it is undone")
    assert_equal [ "UTC", true ], [ @agent.reload.time_zone, @owner.reload.push_errors ]

    call({ "time_zone" => "Atlantis" }, call_id: "nowhere")
    @conversation.invocations.find_by!(call_id: "nowhere").approve!(by: @owner)
    refused = call({ "time_zone" => "Atlantis" }, call_id: "nowhere")
    assert refused[:isError], "Agent's own validation refuses it"
    assert_equal "UTC", @agent.reload.time_zone
  end

  # Under "Ask before what reaches other people" a change to the agent itself asks (Tool.changes_itself).
  test "outside her own self-serve ask, a change to her assistant waits for her answer, and offers no Always" do
    @agent.workspace.update!(approval_policy: "others")
    call({ "title" => "Chief of staff" }, call_id: "t1")
    card = @conversation.invocations.find_by!(call_id: "t1")

    assert card.awaiting_person?
    assert_empty card.always_choices
    assert_equal "Change #{@agent.name}’s settings?", Invocation::Card.new(card).title
    assert_equal({ "Title" => "none → Chief of staff" }, card.details)
    assert_nil @agent.reload.title
  end

  test "anyone else's ask waits for the owner, and only she may allow it" do
    bob = create_user(name: "Bob")
    team = Workspace.create!(name: "Team")
    team.memberships.create!(user: @owner, role: "owner")
    team.memberships.create!(user: bob, role: "member")
    tess = bob.start_agent("Tess", workspace: team)
    @conversation = create_conversation(tess, durable_id: "13")
    @conversation.submit("Call yourself the team's helper and stop Mara's error alerts", request_id: "app-2", author: bob, typed: true)

    call({ "title" => "Team helper", "push_errors" => false }, call_id: "b1")
    card = @conversation.invocations.find_by!(call_id: "b1")
    assert card.awaiting_person?, "a member's ask waits"
    assert_raises(Invocation::NotTheApprover) { card.approve!(by: bob) }

    card.approve!(by: @owner)
    done = call({ "title" => "Team helper", "push_errors" => false }, call_id: "b1")
    assert_not done[:isError], done.to_json
    assert_equal "Team helper", tess.reload.title
    assert_not @owner.reload.push_errors, "the notifications are the owner's"
    assert bob.reload.push_errors, "never the asker's"
  end

  test "a model or a thinking level is paid for: a change asks its owner every time, even where everything is approved, never Always, and shows what it was" do
    stub_catalogue(SONNET, HAIKU)
    with_setting(:pi_durable, :models, [ SONNET[:id], HAIKU[:id] ]) do
      with_setting(:app, :approvals, "everything") do
        @agent.update_columns(model: SONNET[:id], thinking_level: "medium")
        assert_not call({ "title" => "Chief of staff" }, call_id: "t0")[:isError], "a title runs at once here, where everything is approved"
        assert_equal "Chief of staff", @agent.reload.title

        call({ "title" => "Planner", "thinking_level" => "high" }, call_id: "t1")
        thinking = @conversation.invocations.find_by!(call_id: "t1")
        assert thinking.awaiting_person?, "thinking costs, so it asks even here, and the title with it"
        assert_empty thinking.always_choices
        assert_equal "Change #{@agent.name}’s thinking?", Invocation::Card.new(thinking).title
        assert_equal [ "Chief of staff", "medium" ], [ @agent.reload.title, @agent.thinking_level ]

        call({ "model" => "haiku" }, call_id: "m1")
        card = @conversation.invocations.find_by!(call_id: "m1")
        assert card.awaiting_person?, "even where everything is approved"
        assert_empty card.always_choices
        assert_equal "Change #{@agent.name}’s model?", Invocation::Card.new(card).title
        assert_equal({ "Model" => "Claude Sonnet 5.5 → Claude Haiku 5.5" }, card.details)
        assert_equal SONNET[:id], @agent.reload.model

        card.approve!(by: @owner)
        done = call({ "model" => "haiku" }, call_id: "m1")
        assert_equal({ model: SONNET[:id] }, done.dig(:result, :was))
        assert_equal HAIKU[:id], @agent.reload.model
      end
    end
  end

  test "a model it can't tell, or none on offer, is refused before anyone is asked, as /model says it" do
    stub_catalogue(SONNET, HAIKU, HAIKU_API)
    with_setting(:pi_durable, :models, [ SONNET[:id], HAIKU[:id], HAIKU_API[:id] ]) do
      many = call({ "model" => "haiku" }, call_id: "m1")
      assert_match(/\AThat could be Claude Haiku 5.5 on the Claude subscription .* or Claude Haiku 5.5 on the Anthropic API key .*\. Give more of the one you want\.\z/,
        many.dig(:result, :error))
      none = call({ "model" => "gemini" }, call_id: "m2")
      assert_match(/\ANo model matches that name\. You can choose Claude Sonnet 5\.5/, none.dig(:result, :error))
      assert_empty @conversation.invocations.awaiting_person
    end
  end

  test "on the basic plan her assistant's model and thinking are fixed, asked for here as by /model or /thinking" do
    @agent.workspace.update!(self_serve: true)
    with_setting(:pi_durable, :models, [ "local/stand-in", HAIKU[:id], SONNET[:id] ]) do
      with_setting(:app, :default_model, nil) do
        @agent.update_columns(model: HAIKU[:id], thinking_level: "medium")
        assert @agent.reload.basic_plan?
        @conversation.submit("Think harder", request_id: "app-3", author: @owner, typed: true)

        [ { "thinking_level" => "high" }, { "model" => "sonnet" } ].each_with_index do |asked, index|
          refused = call(asked, call_id: "fixed-#{index}")
          assert_equal Agent::BasicPlan.fixed(@agent.workspace), refused.dig(:result, :error), asked.keys.first
        end
        assert_empty @conversation.invocations.awaiting_person
        assert_equal [ HAIKU[:id], "medium" ], [ @agent.reload.model, @agent.thinking_level ]
        assert_not call({ "title" => "Chief of staff" }, call_id: "title")[:isError], "the plan fixes only those two"
      end
    end
  end

  private
    def call(arguments, call_id: "toolu_1")
      payload = invocation_payload(@conversation, tool: "change_settings", arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: "change_settings",
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end

    def stub_catalogue(*models)
      stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: models, signedIn: %w[ anthropic anthropic-api ] }.to_json)
    end
end
