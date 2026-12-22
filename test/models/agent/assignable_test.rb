require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# Make it mine, assign: the owner assigns an agent to one person
# (agents.assignee_id), in a shared workspace of its own.
class Agent::AssignableTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @alice, @bob, @carol = %w[ Alice Bob Carol ].map { create_user(name: it) }
    @alice.personal_workspace.update!(self_serve: true)
    @desk = @alice.start_agent("Desk", defer_setup_jobs: true)
  end

  test "assign moves it to its own shared workspace, sets assignee, and unassign, membership removal or move clears it" do
    assert_nil @desk.assignee
    assert_not @desk.assign_to(@bob.email, by: @bob), "only owner assigns"
    assert @desk.assign_to("Bob@example.com ", by: @alice)

    workspace = @desk.reload.workspace
    assert_equal [ false, true, @alice, [ @desk ], @bob ], [ workspace.personal?, workspace.self_serve?, workspace.owner, workspace.agents.to_a, @desk.assignee ]
    assert_equal [ @alice, @bob ].sort_by(&:id), workspace.members.sort_by(&:id)
    assert_not_includes @alice.personal_workspace.agents, @desk

    assert_not @desk.assign_to(@carol.email, by: @alice), "one assignee at a time"
    assert_not @desk.workspace.member?(@carol)
    assert_not @desk.assign_to(@alice.email, by: @alice)
    assert_not @desk.unassign(by: @bob)
    assert_equal @bob, @desk.reload.assignee

    assert @desk.unassign(by: @alice)
    assert_nil @desk.assignee
    assert_nil @desk.reload.assignee
    assert_equal [ @alice ], @desk.workspace.members.to_a
    assert_not @desk.assign_to(@bob.email, by: @carol)

    # Removing the assignee's membership directly or moving the agent out clears assignee_id.
    assert @desk.assign_to(@bob.email, by: @alice)
    @desk.workspace.memberships.find_by!(user: @bob).destroy!
    assert_nil @desk.reload.assignee

    other = Workspace.make(name: "Other", owner: @alice)
    assert @desk.assign_to(@bob.email, by: @alice)
    assert @desk.move_to(other, by: @alice)
    assert_nil @desk.reload.assignee
  end

  test "ordinary 2-person shared workspaces have no assignee; it stays only alone and empty, else moves atomically" do
    household, solo, crowded = %w[ Household Solo Crowd ].map { @alice.start_agent(it, workspace: Workspace.make(name: it, owner: @alice), defer_setup_jobs: true) }
    household.workspace.memberships.create!(user: @bob, role: "member")
    @alice.start_agent("Other", workspace: crowded.workspace, defer_setup_jobs: true)
    erin = create_user(name: "Erin")

    assert_nil household.reload.assignee, "an ordinary 2-person shared workspace is not an assignment"
    assert_no_changes(-> { solo.workspace }) { assert solo.assign_to(@bob.email, by: @alice) }
    assert_equal @bob, solo.reload.assignee
    [ household, crowded, erin.agents.sole ].each do |agent|
      assert_changes(-> { agent.reload.workspace }) { assert agent.assign_to(@bob.email, by: agent.workspace.owner) }
      assert_equal [ false, [ agent ], @bob ], [ agent.workspace.personal?, agent.workspace.agents.to_a, agent.assignee ]
    end

    @desk.update!(mail_to_agent: @alice.agents.where.not(id: @desk).first)
    assert_no_difference(-> { Workspace.count }) { assert_not @desk.assign_to(@bob.email, by: @alice) }
    assert_match "passes its mail", @desk.errors.full_messages.to_sentence
  end

  test "admission and self-serve walls hold" do
    assert_not @desk.assign_to("nobody@example.test", by: @alice)
    assert_equal @alice.personal_workspace, @desk.reload.workspace

    with_setting(:access, :emails, [ @alice.email ]) do
      assert_not @desk.assign_to(@bob.email, by: @alice)
    end
    assert_equal @alice.personal_workspace, @desk.reload.workspace

    assert @desk.assign_to(@bob.email, by: @alice)
    @bob.personal_workspace.update!(self_serve: true)
    assert_not @bob.agents.first.move_to(@desk.reload.workspace, by: @bob), "assign's move exception is assign-only"
    invitation = @desk.workspace.invitations.build(email: @carol.email, inviter: @alice)
    assert_not invitation.valid?
  end

  test "assigning excludes ordinary OAuth Gmail connectors on its conversations so Bob cannot send through Alice's Gmail" do
    @alice.personal_workspace.update!(self_serve: false)
    gmail = @desk.conversation.mcp_servers.create!(workspace: @desk.workspace, user: @alice, name: "gmail",
      url: "https://gmailmcp.googleapis.com/mcp/v1", oauth_scope: "https://www.googleapis.com/auth/gmail.modify",
      oauth_tokens: { "access_token" => "made-up-root" })
    branch = @desk.conversations.create!(parent: @desk.conversation, root: @desk.conversation, request_id: "b1", durable_id: "b1")
    branch_gmail = branch.mcp_servers.create!(workspace: @desk.workspace, user: @alice, name: "gmail",
      url: "https://gmailmcp.googleapis.com/mcp/v1", oauth_scope: "https://www.googleapis.com/auth/gmail.modify",
      oauth_tokens: { "access_token" => "made-up-branch" })
    calendar = @desk.conversation.mcp_servers.create!(workspace: @desk.workspace, user: @alice, name: "calendar",
      url: "https://calendarmcp.googleapis.com/mcp/v1", oauth_scope: "https://www.googleapis.com/auth/calendar",
      oauth_tokens: { "access_token" => "made-up-cal" })
    assert @desk.conversation.tool("mcp__gmail__send_message"), "Gmail send is offered before assign"

    assert @desk.assign_to(@bob.email, by: @alice)

    [ gmail, branch_gmail ].each do |connector|
      connector.reload
      assert_equal [ false, false ], [ connector.enabled?, connector.signed_in? ], "Gmail disabled and signed out on assign"
    end
    assert_nil @desk.reload.conversation.tool("mcp__gmail__send_message")
    attempt = @desk.conversation.invocations.create!(task_id: "9", call_id: "toolu_g1", tool_name: "mcp__gmail__send_message",
      arguments: { "to" => [ "pat@example.test" ], "subject" => "Hi", "body" => "Test" }, digest: "d",
      state: "pending", expires_at: 1.hour.from_now)
    attempt.advance
    assert_equal "failed", attempt.reload.state
    assert_match "not one of this agent's tools", attempt.error

    calendar.reload
    assert_equal [ @desk.workspace, true, true ], [ calendar.workspace, calendar.enabled?, calendar.signed_in? ], "non-Gmail stays usable"

    # Already in its own shared workspace (no move_to): ordinary Gmail and its inbox are excluded too.
    solo_ws = Workspace.make(name: "Solo", owner: @alice)
    solo = @alice.start_agent("Solo", workspace: solo_ws, defer_setup_jobs: true)
    solo_gmail = solo.conversation.mcp_servers.create!(workspace: solo_ws, user: @alice, name: "gmail",
      url: "https://gmailmcp.googleapis.com/mcp/v1", oauth_scope: "https://www.googleapis.com/auth/gmail.modify",
      oauth_tokens: { "access_token" => "made-up-solo" })
    inbox = solo.create_gmail_inbox!(mcp_server: solo_gmail, enabled_by: @alice, mailbox: "alice@example.test", enabled: true)
    signed_out_gmail = solo.conversation.mcp_servers.create!(workspace: solo_ws, user: @alice, name: "gmail_old",
      url: "https://gmailmcp.googleapis.com/mcp/v1", oauth_scope: "https://www.googleapis.com/auth/gmail.modify")
    stale_grant = signed_out_gmail.gmail_reply_grants.create!(agent: solo, address: "pat@example.test")

    assert solo.assign_to(@bob.email, by: @alice)
    assert_equal [ false, false, false, false ],
      [ solo_gmail.reload.enabled?, solo_gmail.signed_in?, inbox.reload.enabled?, GmailReplyGrant.exists?(stale_grant.id) ]
  end
end
