require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# Make it mine, the take.
class AgentTakeTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, PassboltTestHelper

  PLAN = { "key" => "sk-ant-oat01-#{"b" * 40}" }.freeze

  setup do
    @alice, @bob, @carol = %w[ Alice Bob Carol ].map { create_user(name: it) }
    @desk = @alice.start_agent("Desk", defer_setup_jobs: true)
    @desk.update_column(:model, "anthropic/claude-made-up")
    assert @desk.assign_to(@bob.email, by: @alice)
    @shared = @desk.reload.workspace
  end
  teardown { remove_fake_passbolt }

  test "with a plan of his own, Bob makes it his; assignee clears and Alice cannot take it back" do
    @bob.personal_workspace.credentials.create!(kind: "claude_sub", name: "Bob's plan", secret: PLAN)
    @alice.personal_workspace.credentials.create!(kind: "claude_sub", name: "Alice's plan", secret: PLAN)
    gmail = @shared.mcp_servers.create!(user: @alice, name: "gmail", url: "https://gmailmcp.googleapis.com/mcp/v1",
      oauth_scope: "https://www.googleapis.com/auth/gmail.readonly", oauth_tokens: { "access_token" => "made-up" })
    inbox = @desk.create_gmail_inbox!(mcp_server: gmail, enabled_by: @alice, mailbox: "alice@example.test", enabled: true)
    grant = @desk.saved_sign_in_grants.create!(workspace: @shared, grantor: @alice, vault_scope: "vault", vault_item_id: "item",
      saved_site_origin: "https://bank.example.test", item_name: "Bank")

    assert_equal @alice.personal_workspace, @shared.payer
    sign_in_as @bob
    post agent_ownership_path(@desk)

    assert_redirected_to agent_page_path(@desk)
    assert_equal "Desk is yours now. Alice stays a member until you remove them.", flash[:notice]
    @shared.reload
    assert_equal [ @bob, @bob.personal_workspace, nil ], [ @shared.owner, @shared.payer, @desk.reload.assignee ]
    assert @shared.member?(@alice)
    assert_equal @alice.personal_workspace, gmail.reload.workspace
    assert_not Agent::GmailInbox.exists?(inbox.id)
    assert_not SavedSignInGrant.exists?(grant.id)

    sign_in_as @alice
    post agent_ownership_path(@desk)
    assert_response :not_found
    assert_not @desk.take(by: @alice)
    assert_equal @bob, @shared.reload.owner
  end

  test "without a plan of his own, or while a mailbox or calendar of hers is linked, nothing changes" do
    sign_in_as @bob
    post agent_ownership_path(@desk)
    assert_equal "Once you’ve connected your own plan, you can make Desk yours.", flash[:alert]
    @bob.credentials.create!(kind: "openai_key", name: "Bob's OpenAI", secret: { "key" => "sk-made-up-#{"c" * 30}" })
    post agent_ownership_path(@desk)
    assert_equal "Once you’ve connected your own plan, you can make Desk yours.", flash[:alert]

    @bob.credentials.create!(kind: "claude_sub", name: "Bob's plan", secret: PLAN)
    @desk.calendar_servers.create!(url: "https://dav.example.test/calendars/desk/", vault_entry: "Desk calendar")
    post agent_ownership_path(@desk)
    follow_redirect!
    assert_select "[role=alert]", text: /Alice’s calendar at dav.example.test is linked to Desk. Ask Alice to remove it first./
    @desk.calendar_servers.destroy_all
    mailbox = @desk.mail_accounts.create!(address: "desk@example.test", imap_host: "imap.example.test", vault_entry: "Desk mailbox", read_only: true)
    post agent_ownership_path(@desk)
    assert_equal "Alice’s desk@example.test mailbox is linked to Desk. Ask Alice to remove it first.", flash[:alert]
    assert Agent::MailAccount.exists?(mailbox.id)
    assert_equal @alice, @shared.reload.owner
  end

  test "while its vault or its workspace's lists anything, it stays hers; empty, it can be taken" do
    @bob.credentials.create!(kind: "claude_sub", name: "Bob's plan", secret: PLAN)
    install_fake_passbolt
    @desk.update!(passbolt_private_key: PRIVATE_KEY, passbolt_passphrase: "desk-vault")
    assert_not @desk.take(by: @bob)
    assert_equal [ "Remove the saved sign-ins in Desk’s password manager first." ], @desk.errors.full_messages
    install_fake_passbolt(fail: true)
    assert_not @desk.take(by: @bob)
    assert_match "couldn’t be checked", @desk.errors.full_messages.to_sentence

    @desk.update!(passbolt_private_key: nil, passbolt_passphrase: nil)
    @shared.update!(passbolt_url: "https://vault.example.test", passbolt_private_key: PRIVATE_KEY, passbolt_passphrase: "shared-vault")
    install_fake_native_vault { |operation, *| operation == "list" ? [ { "id" => "1", "name" => "Hers" } ] : {} }
    assert_not @desk.reload.take(by: @bob)
    install_fake_native_vault { |operation, *| operation == "list" ? [] : {} }
    assert @desk.reload.take(by: @bob), @desk.errors.full_messages.to_sentence
    assert_equal [ [ "vault.example.test", passbolt_user(PRIVATE_KEY, "shared-vault") ] ], @native_reads
    assert @shared.reload.passbolt_private_key.present?
  end

  test "a failed unlink leaves Alice the owner, and only the assignee can take (never an ordinary household member)" do
    @bob.credentials.create!(kind: "claude_sub", name: "Bob's plan", secret: PLAN)
    [ "Claude", "Claude (from Desk)" ].each { @alice.personal_workspace.credentials.create!(kind: "claude_sub", name: it, secret: PLAN) }
    @desk.credentials.create!(kind: "claude_sub", name: "Claude", secret: PLAN)
    assert_raises(ActiveRecord::RecordInvalid) { @desk.take(by: @bob) }
    assert_equal [ [ @alice ], [ @alice, @bob ].sort_by(&:id), @alice.personal_workspace, @bob ],
      [ @shared.memberships.owner.map(&:user), @shared.members.sort_by(&:id), @shared.reload.payer, @desk.reload.assignee ]

    @carol.credentials.create!(kind: "claude_sub", name: "Carol's plan", secret: PLAN)
    [ @alice, @carol ].each do |someone|
      sign_in_as someone
      post agent_ownership_path(@desk)
      assert_response :not_found
      assert_not @desk.take(by: someone)
    end

    home = Workspace.make(name: "Household", owner: @alice)
    home.memberships.create!(user: @bob, role: "member")
    bea = @alice.start_agent("Bea", workspace: home, defer_setup_jobs: true)
    bea.update_column(:model, "anthropic/claude-made-up")
    sign_in_as @bob
    post agent_ownership_path(bea)
    assert_response :not_found
    assert_not bea.take(by: @bob)
    assert_equal @alice, home.reload.owner
  end

  test "take is refused while shared workspace holds another agent or member" do
    @bob.credentials.create!(kind: "claude_sub", name: "Bob's plan", secret: PLAN)
    expected = "Desk can’t be yours yet, because its workspace has other people or agents in it. Ask Alice to move them out first."
    other = @alice.start_agent("Other", defer_setup_jobs: true)
    assert other.move_to(@shared, by: @alice)
    assert_not @desk.reload.take(by: @bob)
    assert_equal [ expected ], @desk.errors.full_messages
    assert_equal @alice, other.reload.workspace.owner
    assert other.move_to(@alice.personal_workspace, by: @alice)

    @shared.memberships.create!(user: @carol, role: "member")
    assert_not @desk.reload.take(by: @bob)
    assert_equal [ expected ], @desk.errors.full_messages
    assert_equal @alice, @shared.reload.owner
  end

  test "once taken it thinks only on a plan of the new owner's; with none, a send stops and says where to add one" do
    install_sidecar_settings
    # Saved where he can save one before he owns it: his own workspace's Models page (Agent::Assignable#own_plan?).
    plan = @bob.personal_workspace.credentials.create!(kind: "claude_sub", name: "Bob's plan", secret: PLAN)
    sent = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 31, status: "placed" }.to_json)
    @desk.conversation.update!(durable_id: "12", request_id: "r-12")
    @alice.personal_workspace.credentials.create!(kind: "claude_sub", name: "Alice's plan", secret: PLAN)
    assert_nil @desk.thinking_credential_for, "an owner's own workspace's plan never runs an agent she hasn't taken"
    assert_not @desk.taken_at
    assert @desk.take(by: @bob)
    assert @desk.reload.taken_at
    assert @desk.can_think?

    plan.destroy!
    assert_not @desk.reload.can_think?, "no install plan for a taken agent, shared or self-serve"
    assert_nil @desk.conversation.submit("Hi", request_id: "after-plan")
    assert_not_requested sent
    assert @desk.conversation.submissions.find_by!(request_id: "after-plan").kept_back?, "the sweep neither sends it nor tells it failed"
    link = Agent::BasicPlan.link(@shared)
    assert_equal "I can’t work until a plan is added on the Models page: #{link} Only the owner can add one.",
      Conversation::Failure.sentence(@desk.conversation.reload.failure, @desk.conversation)

    @bob.credentials.create!(kind: "anthropic_key", name: "Bob's key", secret: { "key" => "sk-ant-api03-#{"k" * 40}" })
    assert @desk.reload.can_think?
    assert @desk.tap { it.update_column(:model, "made-up/needs-no-plan") }.can_think?, "a model no plan runs needs none"

    untaken = create_user(name: "Dana").agents.sole.tap { it.workspace.update!(self_serve: true) }
    untaken.update_column(:model, "openai-codex/gpt-made-up")
    assert untaken.can_think?, "untaken, it falls back on the install's plan"
    untaken_sent = stub_request(:post, "#{SIDECAR}/v1/conversations/13/submissions").to_return(status: 202, body: { id: 32, status: "placed" }.to_json)
    create_conversation(untaken, durable_id: "13").submit("Hi", request_id: "untaken")
    assert_requested untaken_sent, times: 1 # an untaken agent’s send goes as before
  ensure
    remove_sidecar_settings
  end

  test "a Gmail inbox on anyone's connector but his own goes with the take; one on his own stays, paused" do
    @bob.credentials.create!(kind: "claude_sub", name: "Bob's plan", secret: PLAN)
    @shared.memberships.create!(user: @carol, role: "member")
    left = @desk.create_gmail_inbox!(mcp_server: gmail_of(@carol, @shared), enabled_by: @alice, mailbox: "carol@example.test", enabled: true)
    @shared.memberships.find_by!(user: @carol).destroy!
    assert @desk.take(by: @bob)
    assert_not Agent::GmailInbox.exists?(left.id), "Carol's connector is held: Bob can never read it"

    post_box = @alice.start_agent("Post", defer_setup_jobs: true).tap { it.update_column(:model, @desk.model) }
    assert post_box.assign_to(@bob.email, by: @alice)
    own = post_box.create_gmail_inbox!(mcp_server: gmail_of(@bob, post_box.workspace), enabled_by: @alice, mailbox: "bob@example.test", enabled: true)
    assert post_box.reload.take(by: @bob), post_box.errors.full_messages.to_sentence
    assert_equal [ false, "The workspace owner changed." ], own.reload.values_at(:enabled, :paused_reason)
  end

  private
    def gmail_of(user, workspace)
      workspace.mcp_servers.create!(user:, name: "gmail_#{user.name.downcase}", url: "https://gmailmcp.googleapis.com/mcp/v1",
        oauth_scope: "https://www.googleapis.com/auth/gmail.readonly", oauth_tokens: { "access_token" => "made-up" })
    end

    def sign_in_as(user) = sign_in_via_ajent(subject: user.oidc_sub, email: user.email, name: user.name)
end
