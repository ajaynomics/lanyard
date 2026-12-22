require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# A member's connector is held while they are out of its workspace (#113):
# derived from the memberships, with no column, so it is released the moment
# they rejoin. The install's connectors are never held.
class McpServer::HeldTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @owner = create_user(name: "Owner", email: "owner@example.test")
    @member = create_user(name: "Member", email: "member@example.test")
    @shared = Workspace.make(name: "Shared", owner: @owner)
    @membership = @shared.memberships.create!(user: @member, role: "member")
    @mcp = @shared.mcp_servers.create!(user: @member, name: "notes", url: "https://mcp.example.test/mcp")
  end

  test "a member's connector is held while they are out of the workspace and released when they rejoin" do
    assert_not @mcp.held?
    assert @mcp.on?

    @membership.destroy!
    assert @mcp.reload.held?
    assert_not @mcp.on?
    assert_equal [ @mcp ], McpServer.held.to_a
    assert_not_includes McpServer.not_held, @mcp
    assert_not_includes McpServer.on, @mcp

    @shared.memberships.create!(user: @member, role: "member")
    assert_not @mcp.reload.held?
    assert_includes McpServer.on, @mcp
  end

  test "an install connector is never held" do
    previous = Rails.application.config.x.install_connectors
    Rails.application.config.x.install_connectors = { wiki: { url: "https://wiki.example.test/mcp", api_key: "install-wiki-key", tools: %w[ search ] } }
    @shared.install_connectors.create!(name: "wiki", api_key: "workspace-wiki-key")
    install = @shared.mcp_servers.create!(user: @member, name: "wiki", url: "https://wiki.example.test/mcp", install: "wiki")
    @membership.destroy!

    assert_not install.reload.held?
    assert_includes McpServer.not_held, install
    assert_not_includes McpServer.held, install
  ensure
    Rails.application.config.x.install_connectors = previous
  end

  test "the workspace's members can be named once for many connectors" do
    assert @mcp.held?(member_user_ids: Set[@owner.id])
    assert_not @mcp.held?(member_user_ids: Set[@owner.id, @member.id])
    assert_not @mcp.on?(member_user_ids: Set[@owner.id])
  end

  test "an off connector is not on, held or not" do
    @mcp.update!(enabled: false)
    assert_not @mcp.on?
    assert_not_includes McpServer.on, @mcp
  end

  test "held, it is refused, only the workspace's owner deletes it, and only token bookkeeping changes" do
    other = create_user(name: "Other", email: "other@example.test")
    @shared.memberships.create!(user: other, role: "member")
    assert @mcp.deletable_by?(other)
    assert_nothing_raised { @mcp.refuse_while_held }

    @membership.destroy!
    @mcp.reload
    error = assert_raises(McpServer::Unreachable) { @mcp.refuse_while_held }
    assert_equal "notes is off: Member left Shared.", error.message
    assert_not @mcp.deletable_by?(other)
    assert @mcp.deletable_by?(@owner)

    assert_not @mcp.update(url: "https://elsewhere.example.test/mcp")
    assert_equal [ "notes is off until Member is back in Shared" ], @mcp.errors.full_messages
    assert @mcp.reload.update(oauth_tokens: { "access_token" => "renewed" }, refresh_error: "Expired", sign_in_needed: true,
      refresh_claim: "claim-1", refresh_claimed_at: Time.current)
  end

  test "held, its Gmail grant can still be revoked, and nothing else rides along with the revocation" do
    @mcp.update_columns(enabled: true, gmail_grant: { "email" => "member@example.test" }, oauth_tokens: { "access_token" => "old" })
    @membership.destroy!
    revoked = { "email" => "member@example.test", "revoked_at" => Time.current.iso8601 }

    [ { enabled: true }, { oauth_tokens: { "access_token" => "kept" } }, { oauth_pending: { "verifier" => "v" } }, { oauth_state: "s" } ].each do |extra|
      assert_not @mcp.reload.update({ gmail_grant: revoked, enabled: false, oauth_tokens: nil, oauth_pending: nil, oauth_state: nil }.merge(extra)), extra.inspect
    end
    assert_not @mcp.reload.update(gmail_grant: { "email" => "other@example.test" }, enabled: false, oauth_tokens: nil)

    @mcp.reload.clear_gmail_grant!(revoked)
    assert_not @mcp.reload.enabled?
    assert_nil @mcp.oauth_tokens
    assert_equal revoked, @mcp.gmail_grant
  end
end
