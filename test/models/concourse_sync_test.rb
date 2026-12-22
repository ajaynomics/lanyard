require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

# A shared workspace keeps one organization on Concourse (ConcourseSyncJob).
class ConcourseSyncTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ConcourseTestHelper
  include ActiveJob::TestHelper

  INSTALL = "Basic #{Base64.strict_encode64("sample-install:install-secret")}".freeze

  setup do
    @concourse = Rails.application.config.x.concourse
    @previous = @concourse.dup
    @concourse.update(install_client_id: "sample-install", install_client_secret: "install-secret")
    @alice, @bob = create_user(name: "Alice"), create_user(name: "Bob")
    @alice.update!(oidc_sub: "42")
    @bob.update!(oidc_sub: "43")
    @calls = []
    @sync = stub_request(:put, %r{\A#{ORIGIN}/api/install/workspaces/\d+\z}).with(headers: { "Authorization" => INSTALL })
      .to_return { |request| @calls << JSON.parse(request.body); answer(@calls.one? ? 201 : 200, organization: "crew-org") }
  end

  teardown { @concourse.replace(@previous) }

  test "a workspace is sent once, by its id, and keeps the organization answered" do
    workspace = make_workspace("Sample Crew")

    assert_requested :put, "#{ORIGIN}/api/install/workspaces/#{workspace.id}", times: 1
    assert_equal [ { "slug" => "sample-crew-#{workspace.id}", "name" => "Sample Crew", "owner_sub" => "42", "members" => [] } ], @calls
    assert_equal "crew-org", workspace.concourse_home
    assert_nil workspace.concourse_home_named_at, "the install named it, not a person"
  end

  test "each member, name and role change is sent; the slug given is kept" do
    workspace = make_workspace("Sample Crew")
    perform_enqueued_jobs { workspace.memberships.create!(user: @bob, role: "member") }
    perform_enqueued_jobs { workspace.update!(name: "Renamed Crew") }
    perform_enqueued_jobs { workspace.memberships.find_by!(user: @bob).update!(role: "admin") }

    assert_equal 4, @calls.size
    assert_equal [ { "sub" => "43", "role" => "member" } ], @calls[1]["members"]
    assert_equal [ "Renamed Crew", "crew-org" ], @calls[2].values_at("name", "slug")
    assert_equal [ { "sub" => "43", "role" => "admin" } ], @calls[3]["members"]

    perform_enqueued_jobs { workspace.memberships.find_by!(user: @bob).destroy! }
    assert_equal [ "42", [] ], @calls.last.values_at("owner_sub", "members")
  end

  test "a refusal keeps nothing and is reported, and the next change asks again" do
    refused = stub_request(:put, %r{\A#{ORIGIN}/api/install/workspaces/\d+\z}).to_return(status: 409)
    report = assert_error_reported(DurableAssistants::Concourse::Client::Error) { @workspace = make_workspace("Sample Crew") }

    assert_equal 409, report.error.status
    assert_equal [ nil, nil ], [ @workspace.concourse_home, @workspace.concourse_home_named_at ]

    remove_request_stub(refused)
    perform_enqueued_jobs { @workspace.memberships.create!(user: @bob, role: "member") }
    assert_equal "crew-org", @workspace.reload.concourse_home
  end

  test "no placeholder sign-in is sent: an owner without one sends nothing, a member is left out" do
    @alice.update!(oidc_sub: "owner:alice@example.test")
    workspace = make_workspace("Sample Crew")
    carol = create_user(name: "Carol").tap { it.update!(oidc_sub: "cloudflare-access:carol@example.test") }
    perform_enqueued_jobs { workspace.memberships.create!(user: carol, role: "member") }
    assert_not_requested @sync

    @alice.update!(oidc_sub: "42")
    perform_enqueued_jobs { workspace.memberships.create!(user: @bob, role: "member") }
    assert_equal [ { "sub" => "43", "role" => "member" } ], @calls.sole["members"]
    assert_no_match "@", @calls.to_json
  end

  test "personal, owner-named or callerless workspaces send nothing" do
    perform_enqueued_jobs { create_user(name: "Carol").personal_workspace.update!(name: "Carol's") }
    named = Workspace.make(name: "Named", owner: @alice)
    clear_enqueued_jobs
    named.name_concourse_home("acme", by: @alice)
    perform_enqueued_jobs { named.memberships.create!(user: @bob, role: "member") }
    assert_not_requested @sync

    with_setting(:concourse, :install_client_secret, nil) { make_workspace("No Caller") }
    assert_not_requested @sync
  end

  # On the install's one Concourse (Concourse.origin), as every workspace; its
  # sends count against the daily allowance of new recipients (Tool::ConcourseSend).
  test "a shared self-serve workspace keeps its organization there too, and its agents join it" do
    stub_request(:put, %r{\A#{ORIGIN}/api/install/workspaces/\d+/agents/\d+\z})
      .to_return(answer(201, agent: { address: "#{ORIGIN}/a2a/crew-org/crew-org/desk", organization: "crew-org", handle: "desk" },
        client_id: "client-1", client_secret: "secret-1", token_endpoint: TOKEN_URL))
    stub_concourse_session
    workspace = perform_enqueued_jobs { Workspace.make(name: "Self Serve", owner: @alice, source: Workspace.new(self_serve: true)) }
    agent = perform_enqueued_jobs { @alice.start_agent("Desk", workspace: workspace.reload) }

    assert_requested :put, "#{ORIGIN}/api/install/workspaces/#{workspace.id}", times: 1
    assert_equal "crew-org", workspace.reload.concourse_home
    assert_requested :put, "#{ORIGIN}/api/install/workspaces/#{workspace.id}/agents/#{agent.id}", times: 1
    assert_equal [ "crew-org", "crew-org/desk" ], agent.concourse_agents.sole.values_at(:organization, :handle)
  end

  # A listed install's Concourse is someone else's, not its own: there a self-serve workspace is someone let in
  # from its waitlist (Admission.self_serve?), and it gets no organization, nor do its agents join one
  # Ordinary shared workspaces there still do.
  test "on a listed install, a let-in waitlist workspace gets no organization and its agents join none" do
    enrol = stub_request(:put, %r{\A#{ORIGIN}/api/install/workspaces/\d+/agents/\d+\z})
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      workspace = perform_enqueued_jobs { Workspace.make(name: "Let In", owner: @alice, source: Workspace.new(self_serve: true)) }
      perform_enqueued_jobs { @alice.start_agent("Desk", workspace: workspace.reload) }
      perform_enqueued_jobs { workspace.update!(name: "Let In Renamed") }
      perform_enqueued_jobs { workspace.memberships.create!(user: @bob, role: "member") }

      assert_not_requested @sync
      assert_not_requested enrol
      assert_nil workspace.reload.concourse_home

      listed = make_workspace("Listed Crew")
      assert_requested :put, "#{ORIGIN}/api/install/workspaces/#{listed.id}", times: 1
    end
  end

  test "an agent speaking elsewhere keeps speaking once the first call names the home" do
    workspace = Workspace.make(name: "Sample Crew", owner: @alice)
    identity = create_concourse_agent(@alice.start_agent("Desk", workspace:, defer_setup_jobs: true))
    perform_enqueued_jobs

    assert_equal "crew-org", workspace.reload.concourse_home
    assert identity.reload.bridge?
    assert_equal @alice, identity.bridge_approved_by
  end

  test "a home its owner names later is never sent or overwritten" do
    workspace = make_workspace("Sample Crew")
    assert workspace.name_concourse_home("acme", by: @alice)

    perform_enqueued_jobs { workspace.memberships.create!(user: @bob, role: "member") }
    assert_requested @sync, times: 1
    assert_equal "acme", workspace.reload.concourse_home
    assert workspace.concourse_home_named_at
  end

  test "an owner who names none after the first call keeps none through later changes" do
    workspace = make_workspace("Sample Crew")
    assert workspace.name_concourse_home(nil, by: @alice)

    perform_enqueued_jobs do
      workspace.memberships.create!(user: @bob, role: "member")
      workspace.update!(name: "Renamed Crew")
    end
    assert_requested @sync, times: 1
    assert_nil workspace.reload.concourse_home
  end

  private
    def make_workspace(name)
      perform_enqueued_jobs { Workspace.make(name:, owner: @alice) }.reload
    end

    def answer(status, body) = { status:, headers: { "Content-Type" => "application/json" }, body: body.to_json }
end
