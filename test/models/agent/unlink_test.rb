require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# Make it mine, unlink: when the
# person an agent is assigned to takes it, the giver's own outside accounts
# stop reaching it, wherever they are kept, and none of her originals is
# touched. Her connections and model plans go back to her own workspace; the
# agent's links to her mailboxes, calendars and Telegram bot go.
class Agent::UnlinkTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  setup do
    @alice, @bob = %w[ Alice Bob ].map { create_user(name: it) }
    @shared = Workspace.make(name: "Desk", owner: @alice)
    @shared.memberships.create!(user: @bob, role: "member")
    @desk = @alice.start_agent("Desk", workspace: @shared, defer_setup_jobs: true)
  end

  test "her connections and plans go back to her own workspace, and its links to her accounts go" do
    wiki = @desk.conversation.mcp_servers.create!(workspace: @shared, user: @alice, name: "teamwiki", url: "https://wiki.example.test/mcp")
    drive = @shared.mcp_servers.create!(user: @alice, name: "drive", url: "https://drive.example.test/mcp")
    bobs = @shared.mcp_servers.create!(user: @bob, name: "bobwiki", url: "https://bob.example.test/mcp")
    branch = @desk.conversations.create!(parent: @desk.conversation, root: @desk.conversation, request_id: "b", durable_id: "2")
    branched = branch.mcp_servers.create!(workspace: @shared, user: @alice, name: "branchwiki", url: "https://branch.example.test/mcp")
    make_core(@desk, drive, bobs)
    plan = @desk.credentials.create!(kind: "claude_sub", name: "Alice's plan", secret: { "key" => "sk-ant-oat01-made-up-for-alice-only" })
    key = @shared.credentials.create!(kind: "anthropic_key", name: "Alice's key", secret: { "key" => "sk-ant-api03-made-up-for-alice-only" })
    @desk.mail_accounts.create!(address: "desk@example.test", imap_host: "imap.example.test", vault_entry: "Desk mailbox", read_only: true)
    @desk.calendar_servers.create!(url: "https://dav.example.test/calendars/desk/", vault_entry: "Desk calendar")
    @desk.create_telegram_bot!(vault_entry: "Desk bot", username: "desk_example_bot")
    unlink = Agent::Unlink.new(@desk, from: @alice)

    assert_equal [ "its teamwiki connection", "its branchwiki connection", "its drive connection", "the model plan Alice's plan", "the model plan Alice's key",
      "its desk@example.test mailbox", "its calendar at dav.example.test", "its Telegram bot" ].sort, unlink.names.sort
    unlink.unlink!

    mine = @alice.personal_workspace
    assert_equal [ [ mine, nil ] ] * 3, [ wiki, branched, drive ].map { it.reload.then { [ it.workspace, it.conversation ] } }
    assert_equal [ mine, mine ], [ plan, key ].map { it.reload.owner }
    assert_equal @shared, bobs.reload.workspace, "only hers go"
    assert_equal [ bobs ], @desk.core_connectors.map(&:mcp_server)
    @desk.reload
    assert_equal [ [] ] * 5, [ @desk.conversation.mcp_servers, @desk.credentials, @shared.reload.credentials, @desk.mail_accounts, @desk.calendar_servers ].map(&:to_a)
    assert_nil @desk.telegram_bot
  end

  # Her phone is her number, not a link: when this agent texts it, another
  # texting agent in a workspace she owns takes over, or, with none, it goes
  # until she has one.
  test "her phone moves to another agent of hers that texts, or goes; anyone else's stays" do
    install_voipms_settings
    @desk.update_column(:phone_number, "4165550101")
    hers = @alice.agents.where(workspace: @alice.personal_workspace).sole
    phone = ApprovalPhone.create!(user: @alice, agent: @desk, number: "6045550199", confirmed_at: Time.current)
    bobs = ApprovalPhone.create!(user: @bob, agent: @desk, number: "6045550188", confirmed_at: Time.current)
    carols = Workspace.make(name: "Carol's", owner: create_user(name: "Carol"))
    carols.memberships.create!(user: @alice, role: "member")
    theirs = carols.owner.start_agent("Theirs", workspace: carols, defer_setup_jobs: true)
    theirs.update_column(:phone_number, "4165550104")

    Agent::Unlink.new(@desk, from: @alice).unlink!
    assert_not ApprovalPhone.exists?(phone.id), "none she owns texts, so nothing of hers can use it"
    assert_not ApprovalPhone.exists?(agent: theirs), "Carol's agent never texts her approvals"

    hers.update_column(:phone_number, "4165550102")
    phone = ApprovalPhone.create!(user: @alice, agent: @desk, number: "6045550199", confirmed_at: Time.current)
    Agent::Unlink.new(@desk, from: @alice).unlink!
    assert_equal [ hers, "6045550199", true ], [ phone.reload.agent, phone.number, phone.confirmed? ]
    assert_equal @desk, bobs.reload.agent

    elsewhere = Workspace.make(name: "Elsewhere", owner: @alice)
    other = @alice.start_agent("Other", workspace: elsewhere, defer_setup_jobs: true)
    other.update_column(:phone_number, "4165550103")
    phone.update!(agent: other)
    Agent::Unlink.new(@desk, from: @alice).unlink!
    assert_equal other, phone.reload.agent
  ensure
    remove_voipms_settings
  end

  # Beside another agent her workspace-wide connection and its workspace's plan
  # serve that one too, so they stay, as does her connection on its thread.
  test "beside another agent, what serves that one too stays" do
    other = @alice.start_agent("Other", workspace: @shared, defer_setup_jobs: true)
    theirs = other.conversation.mcp_servers.create!(workspace: @shared, user: @alice, name: "otherwiki", url: "https://other.example.test/mcp")
    wide = @shared.mcp_servers.create!(user: @alice, name: "drive", url: "https://drive.example.test/mcp")
    plan = @shared.credentials.create!(kind: "claude_sub", name: "Team plan", secret: { "key" => "sk-ant-oat01-made-up-for-the-team" })
    unlink = Agent::Unlink.new(@desk, from: @alice)

    assert_empty unlink.names
    unlink.unlink!
    assert_equal [ [ @shared, other.conversation ], [ @shared, nil ], @shared ],
      [ [ theirs.reload.workspace, theirs.conversation ], [ wide.reload.workspace, wide.conversation ], plan.reload.owner ]
  end

  test "a step that fails leaves everything as it was" do
    wiki = @desk.conversation.mcp_servers.create!(workspace: @shared, user: @alice, name: "teamwiki", url: "https://wiki.example.test/mcp")
    [ "Claude", "Claude (from Desk)" ].each { @alice.personal_workspace.credentials.create!(kind: "claude_sub", name: it, secret: { "key" => "sk-ant-oat01-made-up-hers" }) }
    @desk.credentials.create!(kind: "claude_sub", name: "Claude", secret: { "key" => "sk-ant-oat01-made-up-for-desk" })

    assert_raises(ActiveRecord::RecordInvalid) { Agent::Unlink.new(@desk, from: @alice).unlink! }
    assert_equal [ @shared, @desk.conversation ], [ wiki.reload.workspace, wiki.conversation ]
  end

  test "its Gmail inbox and reply grant on her Gmail go; her Gmail goes home signed in" do
    gmail_of = ->(person) { @shared.mcp_servers.create!(user: person, name: "gmail_#{person.name.downcase}", url: "https://gmailmcp.googleapis.com/mcp/v1",
      oauth_scope: "https://www.googleapis.com/auth/gmail.readonly", oauth_tokens: { "access_token" => "made-up" }) }
    bobs_inbox = @desk.create_gmail_inbox!(mcp_server: gmail_of.(@bob), enabled_by: @bob, mailbox: "bob@example.test", enabled: true)
    Agent::Unlink.new(@desk, from: @alice).unlink!
    assert Agent::GmailInbox.exists?(bobs_inbox.id), "an inbox on someone else's Gmail stays"
    bobs_inbox.destroy!

    gmail = gmail_of.(@alice)
    inbox = @desk.reload.create_gmail_inbox!(mcp_server: gmail, enabled_by: @alice, mailbox: "alice@example.test", enabled: true)
    grant = gmail.gmail_reply_grants.create!(agent: @desk, address: "pat@example.test")

    Agent::Unlink.new(@desk, from: @alice).unlink!

    assert_equal [ false, false ], [ Agent::GmailInbox.exists?(inbox.id), GmailReplyGrant.exists?(grant.id) ]
    gmail.reload
    assert_equal [ @alice.personal_workspace, { "access_token" => "made-up" } ], [ gmail.workspace, gmail.oauth_tokens ]
  end

  test "a plan named like one she already keeps comes back beside it" do
    @alice.personal_workspace.credentials.create!(kind: "claude_sub", name: "Claude", secret: { "key" => "sk-ant-oat01-made-up-hers" })
    plan = @desk.credentials.create!(kind: "claude_sub", name: "Claude", secret: { "key" => "sk-ant-oat01-made-up-for-desk" })

    Agent::Unlink.new(@desk, from: @alice).unlink!

    assert_equal [ @alice.personal_workspace, "Claude (from Desk)" ], [ plan.reload.owner, plan.name ]
  end
end
