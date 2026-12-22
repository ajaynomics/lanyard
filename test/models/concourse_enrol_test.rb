require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

# An agent in a workspace the install keeps on Concourse joins its
# organization with no browser step (598 §9; Concourse #152,
# PUT /api/install/workspaces/:workspace_id/agents/:agent_id): 201 with its
# credential once, 200 after. A credential lost here is reissued through the
# same call with reissue=1, under a new handle; the old one is retired there.
class ConcourseEnrolTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ConcourseTestHelper
  include ActiveJob::TestHelper

  setup do
    @concourse = Rails.application.config.x.concourse
    @previous = @concourse.to_h.slice(:install_client_id, :install_client_secret)
    @concourse.install_client_id, @concourse.install_client_secret = "sample-install", "install-secret"
    @alice = create_user(name: "Alice")
    @alice.update!(oidc_sub: "42")
    stub_request(:put, %r{\A#{ORIGIN}/api/install/workspaces/\d+\z}).to_return(answer(201, organization: "crew"))
    @workspace = perform_enqueued_jobs { Workspace.make(name: "Crew", owner: @alice) }.reload
    @agents = stub_request(:put, %r{\A#{ORIGIN}/api/install/workspaces/#{@workspace.id}/agents/\d+(\?reissue=1)?\z})
      .to_return { |request| answer(201, credential(JSON.parse(request.body)["handle"])) }
    stub_concourse_session
  end

  teardown { @concourse.install_client_id, @concourse.install_client_secret = @previous.values_at(:install_client_id, :install_client_secret) }

  test "a new agent is admitted under its own name, keyed by its id; asking again mints nothing" do
    agent = perform_enqueued_jobs { @alice.start_agent("Desk", workspace: @workspace) }

    identity = agent.concourse_agents.sole
    assert_equal [ "crew", "crew/desk", "admitted" ], [ identity.organization, identity.handle, identity.status ]
    assert_requested :put, "#{ORIGIN}/api/install/workspaces/#{@workspace.id}/agents/#{agent.id}",
      body: { handle: "desk", name: "Desk", owner_sub: "42" }.to_json
    perform_enqueued_jobs { ConcourseEnrolJob.perform_later(agent) }
    assert_requested @agents, times: 1
  end

  test "a taken handle takes the agent's number, and a credential lost here is reissued under a new handle" do
    stub_request(:put, %r{/agents/\d+\z}).with(body: hash_including("handle" => "desk")).to_return(status: 409)
    agent = perform_enqueued_jobs { @alice.start_agent("Desk", workspace: @workspace) }
    assert_equal "crew/desk-#{agent.id}", agent.concourse_agents.sole.handle

    agent.concourse_agents.delete_all
    stub_request(:put, %r{/agents/#{agent.id}\z}).to_return(answer(200, agent: { handle: "desk-#{agent.id}" }))
    perform_enqueued_jobs { ConcourseEnrolJob.perform_later(agent) }

    reissued = agent.concourse_agents.reload.sole
    assert_match %r{\Acrew/desk-#{agent.id}-[a-z0-9]{4}\z}, reissued.handle
    assert_requested :put, "#{ORIGIN}/api/install/workspaces/#{@workspace.id}/agents/#{agent.id}?reissue=1", times: 1
  end

  test "a credential for another token server is kept nowhere; no install caller, no call" do
    stub_request(:put, %r{/agents/\d+\z}).to_return(answer(201, credential("desk").merge(token_endpoint: "https://other.example.test/oauth/token")))
    assert_empty perform_enqueued_jobs { @alice.start_agent("Desk", workspace: @workspace) }.concourse_agents

    with_setting(:concourse, :install_client_secret, nil) { perform_enqueued_jobs { @alice.start_agent("Two", workspace: @workspace) } }
    assert_not_requested :put, %r{/agents/\d+\z}, body: hash_including("name" => "Two")
  end

  test "an agent made before its workspace's first call joins once that call lands" do
    workspace = Workspace.make(name: "Later", owner: @alice)
    agent = @alice.start_agent("Desk", workspace:, defer_setup_jobs: true)
    stub_request(:put, "#{ORIGIN}/api/install/workspaces/#{workspace.id}/agents/#{agent.id}").to_return(answer(201, credential("desk")))
    perform_enqueued_jobs only: ConcourseSyncJob
    perform_enqueued_jobs only: ConcourseEnrolJob

    assert_equal "crew/desk", agent.concourse_agents.sole.handle
  end

  test "an agent a delegated setup made is never enrolled" do
    agent = @alice.start_agent("Report", workspace: @workspace, defer_setup_jobs: true)
    Workspace::AgentSetup.create!(workspace: @workspace, agent:, approved_by: @alice, operator: @alice, request_id: SecureRandom.uuid,
      manager_id: agent.id, manager_name: agent.name, name: "Report", instructions: "Help.", authorization: "Approved")
    perform_enqueued_jobs { agent.reload.enqueue_setup_jobs; ConcourseEnrolJob.perform_later(agent) }

    assert_not_requested @agents
  end

  test "a reissue answered without a credential fails closed: reported, nothing kept" do
    agent = @alice.start_agent("Desk", workspace: @workspace, defer_setup_jobs: true)
    stub_request(:put, %r{/agents/#{agent.id}(\?reissue=1)?\z}).to_return(answer(200, {}))

    assert_error_reported(DurableAssistants::Concourse::Client::Error) { perform_enqueued_jobs { ConcourseEnrolJob.perform_later(agent) } }
    assert_empty agent.concourse_agents.reload
  end

  test "an owner not yet signed in enrols nothing" do
    @alice.update!(oidc_sub: "owner:alice@example.test")
    perform_enqueued_jobs { @alice.start_agent("Desk", workspace: @workspace) }

    assert_not_requested @agents
  end

  test "an answer without both secrets keeps nothing; one at another address is retired there" do
    revoke = stub_request(:post, "#{ORIGIN}/connect/revoke").with(headers: { "Authorization" => "Bearer #{ACCESS_TOKEN}" }).to_return(status: 204)
    [ credential("desk").except(:client_secret), credential("desk").merge(client_secret: ""), credential("desk").merge(client_secret: 123) ].each do |shape|
      stub_request(:put, %r{/agents/\d+\z}).to_return(answer(201, shape))
      assert_error_reported(DurableAssistants::Concourse::Client::Error) { assert_empty perform_enqueued_jobs { @alice.start_agent("Desk", workspace: @workspace) }.concourse_agents }
    end
    assert_not_requested revoke

    stub_request(:put, %r{/agents/\d+\z}).to_return(answer(201, credential("desk").deep_merge(agent: { address: "https://elsewhere.example.test/a2a/crew/crew/desk" })))
    assert_empty perform_enqueued_jobs { @alice.start_agent("Desk", workspace: @workspace) }.concourse_agents
    assert_requested revoke, times: 1
  end

  test "a long name reissued stays within Concourse's 40 characters" do
    agent = @alice.start_agent("A" * 60, workspace: @workspace, defer_setup_jobs: true)
    stub_request(:put, %r{/agents/#{agent.id}\z}).to_return(answer(200, {}))
    perform_enqueued_jobs { ConcourseEnrolJob.perform_later(agent) }

    assert_operator agent.concourse_agents.sole.handle.delete_prefix("crew/").size, :<=, 40
  end

  test "a refusal other than a taken handle asks no second handle" do
    agent = @alice.start_agent("Desk", workspace: @workspace, defer_setup_jobs: true)
    refused = stub_request(:put, %r{/agents/#{agent.id}\z}).to_return(status: 500)

    assert_error_reported(DurableAssistants::Concourse::Client::Error) { perform_enqueued_jobs { ConcourseEnrolJob.perform_later(agent) } }
    assert_requested refused, times: 1
  end

  test "an answer whose agent isn't an object fails closed and is retired" do
    revoke = stub_request(:post, "#{ORIGIN}/connect/revoke").to_return(status: 204)
    stub_request(:put, %r{/agents/\d+\z}).to_return(answer(201, credential("desk").merge(agent: [ "crew/desk" ])))

    assert_error_reported(DurableAssistants::Concourse::Client::Error) { assert_empty perform_enqueued_jobs { @alice.start_agent("Desk", workspace: @workspace) }.concourse_agents }
    assert_requested revoke, times: 1
  end

  test "another 2xx than 200 on a plain call is a failure, and asks no reissue" do
    agent = @alice.start_agent("Desk", workspace: @workspace, defer_setup_jobs: true)
    stub_request(:put, %r{/agents/#{agent.id}\z}).to_return(answer(202, {}))

    report = assert_error_reported(DurableAssistants::Concourse::Client::Error) { perform_enqueued_jobs { ConcourseEnrolJob.perform_later(agent) } }
    assert_equal 502, report.error.status
    assert_not_requested :put, %r{\?reissue=1\z}
  end

  test "a workspace whose first call hasn't landed enrols nothing" do
    @workspace.update_columns(concourse_home: nil)
    assert_no_enqueued_jobs(only: ConcourseEnrolJob) { @alice.start_agent("Desk", workspace: @workspace) }
    perform_enqueued_jobs { ConcourseEnrolJob.perform_later(@workspace.agents.sole) }
    assert_not_requested @agents
  end

  test "a home its owner named enrols nothing" do
    @workspace.name_concourse_home("acme", by: @alice)
    assert_no_enqueued_jobs(only: ConcourseEnrolJob) { @alice.start_agent("Desk", workspace: @workspace) }
    perform_enqueued_jobs { ConcourseEnrolJob.perform_later(@workspace.agents.sole) }
    assert_not_requested @agents
  end

  test "a workspace's later calls don't enrol its agents again" do
    @alice.start_agent("Desk", workspace: @workspace, defer_setup_jobs: true)
    assert_no_enqueued_jobs(only: ConcourseEnrolJob) { ConcourseSyncJob.perform_now(@workspace) }
  end

  test "a handle never ends in a dash, and a name with no letters is agent" do
    agent = @alice.start_agent("Desk", workspace: @workspace, defer_setup_jobs: true)
    agent.update!(name: "#{"a" * (33 - agent.id.to_s.size)} b")
    other = @alice.start_agent("★★★", workspace: @workspace, defer_setup_jobs: true)
    perform_enqueued_jobs { [ agent, other ].each { ConcourseEnrolJob.perform_later(it) } }

    assert_equal "crew/#{"a" * (33 - agent.id.to_s.size)}", agent.concourse_agents.sole.handle
    assert_equal "crew/agent", other.concourse_agents.sole.handle
  end

  private
    def credential(handle)
      { agent: { address: "#{ORIGIN}/a2a/crew/crew/#{handle}", organization: "crew", handle: },
        client_id: "client-1", client_secret: "secret-1", token_endpoint: TOKEN_URL }
    end

    def answer(status, body) = { status:, headers: { "Content-Type" => "application/json" }, body: body.to_json }
end
