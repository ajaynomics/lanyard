require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/mcp_test_helper"

# Purging a person revokes their Google grants (unless another person shares
# that grant), disconnects their Link wallet after Sprites are removed, and
# avoids calling outside services during counts dry-runs.
class User::PurgeTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include AgentTestHelper
  include McpTestHelper

  TOKEN = "https://oauth2.googleapis.com/token".freeze
  TOKENINFO = "https://oauth2.googleapis.com/tokeninfo".freeze
  REVOKE = "https://oauth2.googleapis.com/revoke".freeze
  LINK_REVOKE = "#{DurableAssistants::Link::SIGN_IN}/device/revoke".freeze

  setup do
    install_sidecar_settings
    @saved_link = Rails.application.config.x.link
    Rails.application.config.x.link = { client_id: "link-client-id", client_name: "Lanyard", test_mode: true }

    @alice = create_user(name: "Alice", email: "alice@example.test")
    @agent = @alice.agents.sole
    @workspace = @alice.personal_workspace
    @bob = create_user(name: "Bob", email: "bob@example.test")

    @link_revoked = []
    stub_request(:post, LINK_REVOKE).to_return do |request|
      @link_revoked << URI.decode_www_form(request.body.to_s).to_h["token"]
      { status: 200, body: "{}" }
    end

    @google_revoked = []
    stub_request(:post, REVOKE).to_return do |request|
      @google_revoked << URI.decode_www_form(request.body.to_s).to_h["token"]
      { status: 200, body: "" }
    end
  end

  teardown do
    Rails.application.config.x.link = @saved_link
    remove_sidecar_settings
  end

  test "purge! revokes her Google grants at Google, including multiple connectors" do
    gmail = with_google { google_connector(@alice, :gmail, "refresh-alice-1") }
    calendar = with_google { google_connector(@alice, :calendar, "refresh-alice-2") }

    perform_enqueued_jobs(only: GoogleGrantRevokeJob) { User::Purge.new(@alice).purge! }

    assert_equal %w[ refresh-alice-1 refresh-alice-2 ].sort, @google_revoked.sort
    assert_not User.exists?(@alice.id) # tenancy-ok: proving the purged person is gone
    assert_not Workspace.exists?(@workspace.id) # tenancy-ok: proving the purged workspace is gone
    assert_not Agent.exists?(@agent.id) # tenancy-ok: proving the purged agent is gone
    assert_not McpServer.exists?(gmail.id) # tenancy-ok: proving her connector is gone
    assert_not McpServer.exists?(calendar.id) # tenancy-ok: proving her connector is gone
    assert User.exists?(@bob.id) && @bob.agents.any? # tenancy-ok: proving another person is untouched
  end

  # users:purge on acn.test (16 Dec) raised NoMethodError after its commit: a connector made in her agent's thread
  # goes with the thread, which knows it as its own; its workspace, never read, was gone when it said so to its members.
  test "purge! removes a connector made in her agent's thread, with her workspace" do
    connector = create_mcp_server(@agent, name: "notes", conversation: @agent.conversation)
    assert_equal @workspace.id, connector.workspace_id

    assert_nothing_raised { User::Purge.new(@alice).purge! }

    assert_not McpServer.exists?(connector.id) # tenancy-ok: proving her connector is gone
    assert_not Workspace.exists?(@workspace.id) # tenancy-ok: proving the purged workspace is gone
  end

  test "purge! revokes nothing while another person's connector is on the same Google account" do
    with_google do
      google_connector(@alice, :gmail, "refresh-alice")
      google_connector(@bob, :calendar, "refresh-bob")
    end
    stub_tokeninfo("refresh-alice" => "sub-1", "refresh-bob" => "sub-1")

    with_google { perform_enqueued_jobs(only: GoogleGrantRevokeJob) { User::Purge.new(@alice).purge! } }

    assert_empty @google_revoked
  end

  test "purge! revokes her grant when another person's connector is on a different Google account" do
    with_google do
      google_connector(@alice, :gmail, "refresh-alice")
      google_connector(@bob, :calendar, "refresh-bob")
    end
    stub_tokeninfo("refresh-alice" => "sub-1", "refresh-bob" => "sub-2")

    with_google { perform_enqueued_jobs(only: GoogleGrantRevokeJob) { User::Purge.new(@alice).purge! } }

    assert_equal [ "refresh-alice" ], @google_revoked
  end

  test "purge! disconnects a connected Link wallet after removing Sprites, and counts does not" do
    @agent.create_computer!(provider: "sprites", state: "on")
    @agent.conversation.update!(durable_id: "12")
    @alice.update!(link_session: { "access_token" => "access-1", "refresh_token" => "refresh-1", "expires_at" => 1.hour.from_now.to_i })
    with_google { google_connector(@alice, :gmail, "refresh-alice") }
    removed = stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer").with(query: hash_including({})).to_return(body: "{}")

    assert_no_enqueued_jobs(only: GoogleGrantRevokeJob) { User::Purge.new(@alice).counts }
    assert_empty @link_revoked

    perform_enqueued_jobs(only: GoogleGrantRevokeJob) { User::Purge.new(@alice).purge! }

    assert_requested removed, times: 1
    assert_equal [ "refresh-1" ], @link_revoked
    assert_equal [ "refresh-alice" ], @google_revoked
  end

  test "upstream excludes Google connectors whose grant is revoked on purge, while still counting non-Google connectors" do
    with_google { google_connector(@alice, :gmail, "refresh-alice") }
    create_mcp_server(@agent, name: "notes").tap do
      it.update!(oauth_tokens: { "access_token" => "a", "refresh_token" => "r" })
    end

    upstream = User::Purge.new(@alice).upstream

    assert_equal 1, upstream.fetch("OAuth connectors")
  end

  test "purge! removes a Sprite on a named service from that service" do
    @agent.create_computer!(provider: "sprites", state: "on", sprite_service: "example")
    @agent.conversation.update!(durable_id: "12")
    removed = stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer").with(query: hash_including("service" => "example")).to_return(body: "{}")

    User::Purge.new(@alice).purge!

    assert_requested removed, times: 1
  end

  # Sprites Lane B: the Sprite an SSH computer keeps for its screen goes inline, as a Sprite's does, named
  # alone: no platform or service. One turned off still has it (reading: it may have been made before), and gone already is fine
  # (sprites-bridge.mjs destroy).
  test "purge! removes the Sprite an SSH computer keeps for its screen, and only that Sprite" do
    @agent.create_computer!(provider: "ssh", state: "off", ssh_host: "agent-box.example.test", ssh_user: "agent", folder: "/home/agent/work")
    @agent.conversation.update!(durable_id: "12")
    sprite = @agent.computer.name
    # Exactly the scope (Agent::Access: the person, and the agent as workspaceId) and the Sprite's name; no platform or service.
    removed = stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer")
      .with(query: { "computer" => sprite, "actorId" => @alice.id.to_s, "workspaceId" => @agent.id.to_s }).to_return(body: "{}")

    User::Purge.new(@alice).purge!

    assert_requested removed, times: 1
    assert_not Computer.exists?(name: sprite) # tenancy-ok: proving the purged agent's computer row is gone
  end

  test "purge! asks to remove no Sprite for an SSH computer where the install offers no Sprites" do
    with_setting(:pi_durable, :computers, %w[ local ssh ]) do
      @agent.create_computer!(provider: "ssh", state: "on", ssh_host: "agent-box.example.test", ssh_user: "agent", folder: "/home/agent/work")
      @agent.conversation.update!(durable_id: "12")

      User::Purge.new(@alice).purge!

      assert_not_requested :delete, %r{#{SIDECAR}/v1/conversations/12/computer}
      assert_not User.exists?(@alice.id) # tenancy-ok: proving the purge finished
    end
  end

  test "a Sprite failure stops purge! before disconnecting wallet or revoking Google grants" do
    @agent.create_computer!(provider: "sprites", state: "on")
    @agent.conversation.update!(durable_id: "12")
    @alice.update!(link_session: { "access_token" => "access-1", "refresh_token" => "refresh-1", "expires_at" => 1.hour.from_now.to_i })
    with_google { google_connector(@alice, :gmail, "refresh-alice") }
    stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer").with(query: hash_including({})).to_return(status: 503, body: "{}")

    assert_no_enqueued_jobs(only: GoogleGrantRevokeJob) do
      assert_raises(DurableAssistants::PiDurable::Client::Error) { User::Purge.new(@alice).purge! }
    end
    assert_empty @link_revoked
    assert User.exists?(@alice.id) # tenancy-ok: proving the failed purge left the person intact
  end

  test "purge! nullifies revoked_by on another workspace's agent setup without deleting the setup" do
    setup = create_agent_setup(@bob.personal_workspace, approved_by: @bob, operator: @bob,
      revoked_by: @alice, revoked_at: Time.current, request_id: "11111111-2222-3333-4444-555555555501")

    assert_nil User::Purge.new(@alice).refusal
    User::Purge.new(@alice).purge!

    assert_not User.exists?(@alice.id) # tenancy-ok: proving the purged person is gone
    assert_nil setup.reload.revoked_by_id
  end

  test "purge! nullifies undone_by on another workspace's agent setup without deleting the setup" do
    setup = create_agent_setup(@bob.personal_workspace, approved_by: @bob, operator: @bob,
      undone_by: @alice, undone_at: Time.current, request_id: "11111111-2222-3333-4444-555555555502")

    assert_nil User::Purge.new(@alice).refusal
    User::Purge.new(@alice).purge!

    assert_not User.exists?(@alice.id) # tenancy-ok: proving the purged person is gone
    assert_nil setup.reload.undone_by_id
  end

  test "purge! refuses when the person is operator on another workspace's agent setup" do
    membership = @bob.personal_workspace.memberships.create!(user: @alice, role: "member")
    setup = create_agent_setup(@bob.personal_workspace, approved_by: @bob, operator: @alice,
      request_id: "11111111-2222-3333-4444-555555555503")
    membership.destroy!

    assert_nil User::Purge.new(@alice).refusal
    assert_raises(User::Purge::Refused) { User::Purge.new(@alice).purge! }
    assert User.exists?(@alice.id) # tenancy-ok: proving the refused purge left the person intact
    assert_equal @alice.id, setup.reload.operator_id
  end

  test "purge! refuses when the person is approved_by on another workspace's agent setup" do
    shared = Workspace.make(name: "Shared", owner: @alice)
    bob_membership = shared.memberships.create!(user: @bob, role: "member")
    manager = shared.agents.create!(user: @bob, name: "Manager", instructions: "Help.",
      model: @bob.agents.sole.model, thinking_level: @bob.agents.sole.thinking_level)
    setup = create_agent_setup(shared, approved_by: @alice, operator: @bob, manager: manager,
      request_id: "11111111-2222-3333-4444-555555555504")
    bob_membership.take_ownership
    shared.memberships.find_by!(user: @alice).destroy!

    assert_nil User::Purge.new(@alice).refusal
    assert_raises(User::Purge::Refused) { User::Purge.new(@alice).purge! }
    assert User.exists?(@alice.id) # tenancy-ok: proving the refused purge left the person intact
    assert_equal @alice.id, setup.reload.approved_by_id
  end

  private
    def create_agent_setup(workspace, approved_by:, operator:, request_id:, manager: workspace.agents.first, **attrs)
      Workspace::AgentSetup.create!(workspace: workspace, approved_by: approved_by, operator: operator,
        request_id: request_id, manager_id: manager.id, manager_name: manager.name,
        name: "Report", instructions: "Help.", authorization: "Approved", **attrs)
    end
    def google_connector(user, kind, refresh_token)
      user.mcp_servers.create!(name: kind.to_s, workspace: user.personal_workspace, **McpServer.gallery_attributes(kind),
        oauth_tokens: { "access_token" => "access-#{refresh_token}", "refresh_token" => refresh_token, "expires_at" => 1.hour.from_now.to_i })
    end

    def with_google(&)
      x = Rails.application.config.x
      saved, x.connectors = x.connectors, x.connectors.to_h.deep_merge(apps: { google: { client_id: "instance-id", client_secret: "instance-secret" } })
      yield
    ensure
      x.connectors = saved
    end

    def stub_tokeninfo(subjects)
      stub_request(:post, TOKEN).to_return do |request|
        refresh = URI.decode_www_form(request.body.to_s).to_h["refresh_token"]
        { status: 200, body: { access_token: "fresh-#{refresh}", expires_in: 3600 }.to_json }
      end
      stub_request(:post, TOKENINFO).to_return do |request|
        token = URI.decode_www_form(request.body.to_s).to_h["access_token"]
        key = token.delete_prefix("fresh-").delete_prefix("access-")
        { status: 200, body: { sub: subjects.fetch(key) }.to_json }
      end
    end
end
