require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

# An agent moved between two workspaces the install keeps on Concourse takes
# its identity there with it (Concourse #152, POST
# /api/install/workspaces/:workspace_id/agents/:agent_id/move): asked first,
# so Concourse refusing, say for its open tasks, refuses the move here.
class ConcourseMoveTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ConcourseTestHelper
  include ActiveJob::TestHelper

  setup do
    @concourse = Rails.application.config.x.concourse
    @previous = @concourse.dup
    @concourse.update(install_client_id: "sample-install", install_client_secret: "install-secret")
    @alice = create_user(name: "Alice").tap { it.update!(oidc_sub: "42") }
    stub_request(:put, %r{\A#{ORIGIN}/api/install/workspaces/\d+\z}).to_return { answer(201, organization: "org-#{it.uri.path.split("/").last}") }
    stub_request(:put, %r{\A#{ORIGIN}/api/install/workspaces/\d+/agents/\d+\z}).to_return { answer(201, credential("org-#{it.uri.path.split("/")[4]}", "client-1")) }
    stub_concourse_session
    @crew, @team = perform_enqueued_jobs { [ Workspace.make(name: "Crew", owner: @alice), Workspace.make(name: "Team", owner: @alice) ] }.map(&:reload)
    @agent = perform_enqueued_jobs { @alice.start_agent("Desk", workspace: @crew) }
    @path = "#{ORIGIN}/api/install/workspaces/#{@crew.id}/agents/#{@agent.id}/move"
  end

  teardown { @concourse.replace(@previous) }

  test "the identity goes with it, with the destination's credential, asked before anything moves" do
    move = stub_request(:post, @path).with(body: { to_workspace_id: @team.id, owner_sub: "42" }.to_json)
      .to_return(answer(201, credential("org-#{@team.id}", "client-2")))
    @agent.concourse_agents.sole.update_columns(cursor: "7", push_token: "push-1", checked_at: Time.current, check_error: "old")

    assert @agent.move_to(@team, by: @alice)
    assert_requested move, times: 1
    identity = @agent.concourse_agents.sole.reload
    assert_equal [ "org-#{@team.id}", "org-#{@team.id}/desk", "client-2" ], [ identity.organization, identity.handle, identity.client_id ]
    assert_not identity.bridge?
    assert_equal [ nil ] * 4, identity.values_at(:cursor, :push_token, :checked_at, :check_error)
  end

  test "Concourse refusing, say for open tasks, refuses the move; the agent and its identity stay" do
    stub_request(:post, @path).to_return(status: 409)

    reports = capture_error_reports(DurableAssistants::Concourse::Client::Error) { assert_not @agent.move_to(@team, by: @alice) }
    assert_equal [ [ true, { agent_id: @agent.id } ] ], reports.map { [ it.handled, it.context.slice(:agent_id) ] }, "reported once, handled, naming the agent"
    assert_match "Concourse didn't move Desk (Concourse refused (409).)", @agent.errors.full_messages.to_sentence
    assert_equal [ @crew, "org-#{@crew.id}", "client-1" ], [ @agent.reload.workspace, *@agent.concourse_agents.sole.values_at(:organization, :client_id) ]
  end

  test "to a workspace the install doesn't keep, nothing is asked: the identity is a bridge, as before" do
    assert @agent.move_to(@alice.personal_workspace, by: @alice)
    assert_not_requested :post, %r{/move\z}
    assert_equal "org-#{@crew.id}", @agent.concourse_agents.sole.organization
  end

  test "Concourse's own reason for refusing is the one shown" do
    stub_request(:post, @path).to_return(answer(409, error: "open_tasks"))

    assert_not @agent.move_to(@team, by: @alice)
    assert_match "Concourse didn't move Desk (open_tasks)", @agent.errors.full_messages.to_sentence
  end

  test "an answer of 200 carries no move: refused, and the identity stays" do
    stub_request(:post, @path).to_return(answer(200, credential("org-#{@team.id}", "client-2")))

    assert_not @agent.move_to(@team, by: @alice)
    assert_match "Concourse answered 200 with no credential.", @agent.errors.full_messages.to_sentence
    assert_equal [ @crew, "client-1" ], [ @agent.reload.workspace, @agent.concourse_agents.sole.client_id ]
  end

  test "a move refused here asks nothing of Concourse" do
    bob = create_user(name: "Bob")
    [ @crew, @team ].each { it.memberships.create!(user: bob, role: "member") }

    assert_not @agent.move_to(@team, by: bob)
    assert_not @agent.move_to(@crew, by: @alice)
    assert_not_requested :post, %r{/move\z}
  end

  test "with nothing kept on Concourse to take, the move asks nothing there" do
    {
      "no identity" => -> { @agent.concourse_agents.delete_all },
      "only a bridge in another organization" => -> { @agent.concourse_agents.sole.update_columns(organization: "other-org") },
      "from a home a person named" => -> { @crew.update_columns(concourse_home_named_at: Time.current) },
      "to a workspace with no home yet" => -> { @team.update_columns(concourse_home: nil) },
      "to a home a person named" => -> { @team.update_columns(concourse_home_named_at: Time.current) },
      "to an owner with no Concourse sub" => -> { @alice.update_columns(oidc_sub: "owner:#{@alice.id}") }
    }.each do |label, change|
      agent = perform_enqueued_jobs { @alice.reload.start_agent("Desk #{label}", workspace: @crew) }
      @agent = agent
      change.call
      assert agent.move_to(@team.reload, by: @alice.reload), label
      assert_not_requested :post, %r{/move\z}
      [ @crew, @team ].each { it.update_columns(concourse_home: "org-#{it.id}", concourse_home_named_at: nil) }
      @alice.update_columns(oidc_sub: "42")
    end
  end

  private
    def credential(organization, client_id)
      { agent: { address: "#{ORIGIN}/a2a/#{organization}/#{organization}/desk", organization:, handle: "desk" },
        client_id:, client_secret: "secret-1", token_endpoint: TOKEN_URL }
    end

    def answer(status, body) = { status:, headers: { "Content-Type" => "application/json" }, body: body.to_json }
end
