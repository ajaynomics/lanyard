require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/mcp_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# A connector a member set up in a shared workspace goes off when they leave
# the workspace, kept untouched and unused until they rejoin or the workspace's
# owner deletes it. Install connectors belong to the install and stay on.
class RemovedMemberConnectorsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, McpTestHelper, PassboltTestHelper, ActiveJob::TestHelper

  GMAIL_THREADS = "https://gmail.googleapis.com/gmail/v1/users/me/threads?q=hi&maxResults=10".freeze
  CLIO_TOKEN = "https://app.clio.com/oauth/token".freeze

  setup do
    install_sidecar_settings
    install_fake_passbolt(name: "Clio app", uri: "https://app.clio.com")

    @owner = create_user(name: "Owner", email: "owner@example.test")
    @member = create_user(name: "Member", email: "member@example.test")
    @other = create_user(name: "Other", email: "other@example.test")

    @shared = Workspace.make(name: "Shared", owner: @owner)
    @membership = @shared.memberships.create!(user: @member, role: "member")
    @shared.memberships.create!(user: @other, role: "member")
    @agent = @owner.start_agent("Desk", workspace: @shared)

    @mcp = @shared.mcp_servers.create!(user: @member, name: "notes", url: "https://mcp.example.test/mcp",
      refreshed_at: Time.current, tools: [ mcp_tool("read_note") ])
    @gmail = with_google_app do
      @shared.mcp_servers.create!(user: @member, name: "gmail", **McpServer.gallery_attributes(:gmail),
        refreshed_at: Time.current,
        oauth_tokens: { "access_token" => "gmail-access", "refresh_token" => "gmail-refresh", "expires_at" => 1.hour.from_now.to_i })
    end
    @clio = @shared.mcp_servers.create!(user: @member, name: "clio", **McpServer.gallery_attributes(:clio),
      vault_entry: "Clio app", refreshed_at: Time.current,
      oauth_tokens: { "access_token" => "clio-access", "refresh_token" => "clio-refresh", "expires_at" => 20.days.from_now.to_i })
  end

  teardown do
    remove_fake_passbolt
    remove_sidecar_settings
  end

  test "a removed member's connector is off, and refuses calls, refreshes and sign-in" do
    @membership.destroy!

    assert_equal "off", @mcp.reload.status
    assert_raises(McpServer::Unreachable) { @mcp.call_tool("read_note", {}) }
    assert_raises(McpServer::Unreachable) { @mcp.sign_in_url }
    assert_raises(McpServer::Unreachable) { @mcp.finish_sign_in("code" => "x") }

    @mcp.refresh
    assert_not_requested :post, "https://mcp.example.test/mcp"
  end

  # Starting a sign-in no longer clears the one that works (#1481): a member's connector keeps its tokens, held and
  # unused, as leaving keeps them. What came back after they left saves nothing new, signed in before or not.
  test "a sign-in started before the member left is refused when it comes back, and no tokens are kept" do
    kept = @clio.oauth_tokens
    state = Rack::Utils.parse_query(URI(@clio.sign_in_url).query).fetch("state")
    @membership.destroy!

    get connectors_callback_path(state: state, code: "clio-code")

    assert_response :bad_request
    assert_not_requested :post, CLIO_TOKEN
    assert_equal kept, @clio.reload.oauth_tokens, "only the tokens from before, held with the connector"
    assert @clio.held?

    @membership = @shared.memberships.create!(user: @member, role: "member")
    @clio.update!(oauth_tokens: nil)
    state = Rack::Utils.parse_query(URI(@clio.sign_in_url).query).fetch("state")
    @membership.destroy!

    get connectors_callback_path(state: state, code: "clio-code")

    assert_response :bad_request
    assert_not_requested :post, CLIO_TOKEN
    assert_nil @clio.reload.oauth_tokens
  end

  test "removed member's connectors are hidden from tools, and refused on token reads, inbox polls, Clio renewal and downloads" do
    inbox = @agent.create_gmail_inbox!(mcp_server: @gmail, enabled_by: @owner, mailbox: "member@example.test", history_id: "10", enabled: true)
    @membership.destroy!

    assert @mcp.reload.held?
    assert_not @mcp.on?
    assert_includes McpServer.held, @mcp
    assert_not_includes McpServer.on, @mcp
    assert_not_includes @agent.conversation.connectors, @mcp
    assert_not_includes @agent.default_connectors, @mcp

    with_google_app do
      google = McpServer::Google.new(@gmail)
      assert_raises(McpServer::Unreachable) { google.preview("send_draft", { "draft_id" => "d1" }) }
      assert_raises(McpServer::Unreachable) { google.reply_thread("t1") }
      assert_raises(McpServer::Unreachable) { google.sent_id("m1") }
      assert_raises(McpServer::Unreachable) { google.read_gmail_inbox { |_client| flunk "must not yield held token" } }
    end

    assert_not Agent::GmailInbox.supports?(@gmail.reload)
    inbox.fetch
    assert_not inbox.reload.enabled?
    assert_equal "Member left Shared, so their Gmail connection is off. Turn the inbox back on with a Gmail connection that’s on.", inbox.paused_reason

    assert_raises(McpServer::Unreachable) { McpServer::Clio.new(@clio).renew }

    active_clio = @shared.mcp_servers.create!(user: @other, name: "other_clio", **McpServer.gallery_attributes(:clio),
      vault_entry: "Clio app", refreshed_at: Time.current,
      oauth_tokens: { "access_token" => "other-access", "refresh_token" => "other-refresh", "expires_at" => 20.days.from_now.to_i })
    stub_request(:post, CLIO_TOKEN).with(body: hash_including("refresh_token" => "other-refresh"))
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
        body: { access_token: "other-fresh", refresh_token: "other-refresh-2", token_type: "bearer", expires_in: 3600 }.to_json)

    assert_no_error_reported do
      ClioTokenRefreshJob.perform_now
    end
    assert_equal "clio-refresh", @clio.reload.oauth_tokens["refresh_token"]
    assert_equal "other-refresh-2", active_clio.reload.oauth_tokens["refresh_token"]

    invocation = @agent.conversation.invocations.create!(
      task_id: "task-1", call_id: "call-1", tool_name: "mcp__gmail__get_attachment",
      digest: "digest-1", state: "succeeded",
      arguments: { "message_id" => "m1", "attachment_id" => "a1" },
      result: { "file" => { "name" => "a.txt" } }
    )
    assert_nil invocation.download_file
  end

  test "a held connector a conversation has of its own lists no tools in it" do
    own = @agent.conversation.mcp_servers.create!(user: @member, name: "own_notes", workspace: @shared, url: "https://own.example.test/mcp",
      refreshed_at: Time.current, tools: [ mcp_tool("read_own") ])
    assert_includes @agent.conversation.reload.connectors, own

    @membership.destroy!

    assert_not_includes @agent.conversation.reload.connectors, own
    assert_not_includes @agent.conversation.tools.map(&:tool_name), "mcp__own_notes__read_own"
  end

  test "an inbox whose connector can no longer read it, though not held, pauses without asking Google" do
    inbox = @agent.create_gmail_inbox!(mcp_server: @gmail, enabled_by: @owner, mailbox: "member@example.test", history_id: "10", enabled: true)
    @gmail.update!(token: "header-token")

    with_google_app { inbox.fetch }

    assert_not inbox.reload.enabled?
    assert_equal "Choose a Gmail connector in this workspace.", inbox.paused_reason
    assert_not_requested :any, /googleapis\.com/
  end

  test "rejoining the workspace releases held connectors automatically" do
    @membership.destroy!
    assert @gmail.reload.held?

    @shared.memberships.create!(user: @member, role: "member")

    assert_not @gmail.reload.held?
    assert @gmail.on?
    assert_includes @agent.conversation.connectors, @gmail

    stub_request(:get, GMAIL_THREADS)
      .with(headers: { "Authorization" => "Bearer gmail-access" })
      .to_return(status: 200, body: { threads: [] }.to_json)

    result = with_google_app { @gmail.call_tool("search_threads", { query: "hi" }) }
    assert_equal({ "threads" => [] }, result["structuredContent"])
  end

  test "a held connector's page says why it is off, and only the workspace's owner may delete it" do
    @membership.destroy!

    other_session = open_session_for(@other, name: "Other")
    other_session.get workspace_connectors_path(@shared)
    other_session.assert_response :success
    assert_includes other_session.response.body, "Off since Member left Shared"

    other_session.get connector_path(@gmail)
    other_session.assert_response :success
    assert_includes other_session.response.body, "Off since Member left Shared. No assistant uses it. Member’s sign-in and key stay saved, unused, and it comes back on if Member rejoins."
    assert_no_match %r{button[^>]*>Delete</button>}, other_session.response.body
    other_session.delete connector_path(@gmail)
    other_session.assert_response :not_found
    assert McpServer.exists?(@gmail.id) # tenancy-ok: proving non-owner delete left it

    owner_session = open_session_for(@owner, name: "Owner")
    owner_session.get connector_path(@gmail)
    owner_session.assert_response :success
    assert_includes owner_session.response.body, "Off since Member left Shared"
    assert_includes owner_session.response.body, "Delete gmail? Member’s sign-in and key for it are deleted too."

    owner_session.delete connector_path(@gmail)
    owner_session.assert_response :redirect
    assert_not McpServer.exists?(@gmail.id) # tenancy-ok: proving owner deleted the held connector
  end

  test "a held connector refuses every change from its pages" do
    @membership.destroy!
    other_session = open_session_for(@other, name: "Other")

    [
      [ :patch, connector_path(@gmail), { connector: { enabled: "0" } } ],
      [ :post, connector_refresh_path(@gmail), {} ],
      [ :post, connector_sign_in_path(@gmail), {} ],
      [ :delete, connector_sign_in_path(@gmail), {} ],
      [ :patch, connector_tool_path(@gmail, name: "search_threads"), { on: "0" } ],
      [ :post, connector_client_secret_setup_path(@gmail), {} ],
      [ :post, connector_gmail_reply_grants_path(@gmail), { gmail_reply_grant: { agent_id: @agent.id, address: "x@example.test" } } ],
      [ :post, connector_google_account_start_path(@gmail), { expected_email: "member@example.test" } ],
      [ :patch, agent_core_connector_path(@agent, @gmail), { on: "1" } ]
    ].each do |method, path, params|
      other_session.public_send(method, path, params:)
      other_session.assert_response :not_found, "expected #{method.upcase} #{path} to be refused while held"
    end
    assert_equal true, @gmail.reload.enabled?
  end

  test "checking connectors on a turn does not run an N+1 membership query per connector" do
    baseline_turn = count_queries { assert_includes @agent.conversation.connectors, @mcp }
    baseline_default = count_queries { assert_includes @agent.default_connectors, @mcp }

    # Conversation switch-off override must still suppress a same-named global connector.
    @agent.conversation.mcp_servers.create!(user: @member, name: "notes", workspace: @shared, enabled: false)
    assert_not_includes @agent.conversation.connectors, @mcp

    # Add 4 more connectors (global + conversation-own, active + removed-member) and prove queries do not scale with N.
    extra = create_user(name: "Extra", email: "extra@example.test")
    extra_membership = @shared.memberships.create!(user: extra, role: "member")
    @shared.mcp_servers.create!(user: @other, name: "extra_g1", url: "https://g1.example.test/mcp", refreshed_at: Time.current)
    @shared.mcp_servers.create!(user: extra, name: "extra_g2", url: "https://g2.example.test/mcp", refreshed_at: Time.current)
    @agent.conversation.mcp_servers.create!(user: @other, name: "extra_c1", workspace: @shared, url: "https://c1.example.test/mcp", refreshed_at: Time.current)
    @agent.conversation.mcp_servers.create!(user: extra, name: "extra_c2", workspace: @shared, url: "https://c2.example.test/mcp", refreshed_at: Time.current)
    extra_membership.destroy!

    after_turn = count_queries { @agent.conversation.connectors }
    after_default = count_queries { Agent.new(workspace: @shared).default_connectors }

    assert_equal 0, after_turn[:memberships], "expected no per-connector EXISTS queries on Conversation#connectors, got #{after_turn[:sql]}"
    assert_equal 0, after_default[:memberships], "expected no per-connector EXISTS queries on Agent#default_connectors, got #{after_default[:sql]}"
    assert_operator after_turn[:total], :<=, baseline_turn[:total] + 1
    assert_equal baseline_default[:total], after_default[:total]
  end

  private
    def open_session_for(user, name:)
      open_session.tap do |session|
        mock_ajent_auth(subject: user.oidc_sub, email: user.email, name: name)
        session.get "/auth/ajent/callback"
        session.follow_redirect! while session.response.redirect?
      end
    end

    def count_queries
      sql = []
      callback = lambda do |*, payload|
        next if payload[:cached] || payload[:name].in?(%w[ SCHEMA TRANSACTION ])

        sql << payload[:sql]
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      memberships = sql.count { it.include?("FROM \"workspace_memberships\"") && !it.include?("EXISTS") }
      exists = sql.count { it.include?("EXISTS (SELECT 1 FROM \"workspace_memberships\"") || it.match?(/SELECT 1 AS one FROM "workspace_memberships"/) }
      { total: sql.size, memberships: exists, pluck: memberships, sql: sql }
    end
    def with_google_app
      x = Rails.application.config.x
      saved, x.connectors = x.connectors, x.connectors.to_h.deep_merge(apps: { google: { client_id: "instance-id", client_secret: "instance-secret" } })
      yield
    ensure
      x.connectors = saved
    end
end
