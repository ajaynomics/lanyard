require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# One Google sign-in for Gmail, Calendar and Drive (McpServer::GoogleBundle): it
# asks Google once for all three and connects only what Google granted. Each
# service then signs out on its own, and the last one out ends the grant at Google.
class GoogleBundleSignInTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  TOKEN = "https://oauth2.googleapis.com/token".freeze
  REVOKE = "https://oauth2.googleapis.com/revoke".freeze
  DOESNT_MATCH = "That sign-in doesn’t match one you started, or it was already used. Start again.".freeze
  NOTHING_TAKEN = "Nothing was connected from that Google sign-in.".freeze

  setup do
    @apps = Rails.application.config.x.connectors[:apps]
    Rails.application.config.x.connectors[:apps] = { google: { client_id: "install-client", client_secret: "synthetic-install-secret" } }
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @workspace = @user.personal_workspace
    @revoked = []
    stub_request(:post, REVOKE).to_return do |request|
      @revoked << URI.decode_www_form(request.body.to_s).to_h["token"]
      { status: 200, body: "" }
    end
  end

  teardown { Rails.application.config.x.connectors[:apps] = @apps }

  test "a person who unticks Drive at Google connects Gmail and Calendar only, and Drive stays unconnected" do
    asked = connect_google(:gmail, :calendar)

    assert_equal scopes(:gmail, :calendar, :drive).sort, asked.sort, "one sign-in asks for all three, and nothing more"
    assert_redirected_to workspace_connectors_path(@workspace)
    assert_equal "Signed in to Google for gmail and calendar. Listing their tools…", flash[:notice]
    gmail, calendar = mine(:gmail).sole, mine(:calendar).sole
    assert gmail.signed_in?
    assert calendar.signed_in?
    assert_equal "synthetic-access", gmail.oauth_tokens["access_token"]
    assert_equal McpServer.gallery_attributes(:calendar)[:oauth_scope], calendar.oauth_scope
    assert_empty mine(:drive), "Drive was not granted, so it is not connected"
  end

  test "disconnecting one service leaves the other two signed in, and the grant at Google stands" do
    connect_google(:gmail, :calendar, :drive)
    gmail = mine(:gmail).sole

    perform_enqueued_jobs(only: GoogleGrantRevokeJob) { delete connector_sign_in_path(gmail) }

    assert_not gmail.reload.signed_in?
    assert mine(:calendar).sole.signed_in?
    assert mine(:drive).sole.signed_in?
    assert_empty @revoked
  end

  test "disconnecting the last Google service ends the grant at Google" do
    connect_google(:gmail, :calendar, :drive, refresh: "synthetic-bundle-refresh")

    perform_enqueued_jobs(only: GoogleGrantRevokeJob) do
      delete connector_sign_in_path(mine(:gmail).sole)
      delete connector_sign_in_path(mine(:calendar).sole)
      assert_empty @revoked, "Drive still holds the grant"
      delete connector_sign_in_path(mine(:drive).sole)
    end

    assert_equal [ "synthetic-bundle-refresh" ], @revoked
  end

  test "a person who already has Gmail connected runs the one sign-in: that Gmail is updated, neither duplicated nor broken" do
    gmail = @workspace.mcp_servers.create!(**McpServer.gallery_attributes(:gmail), user: @user, name: "gmail",
      oauth_tokens: { "access_token" => "old-access", "refresh_token" => "old-refresh", "scope" => scopes(:gmail).join(" ") })

    connect_google(:gmail, :calendar, :drive, access: "new-access", refresh: "new-refresh")

    assert_equal [ gmail ], mine(:gmail)
    gmail.reload
    assert_equal [ "new-access", "new-refresh" ], gmail.oauth_tokens.values_at("access_token", "refresh_token")
    assert gmail.enabled?
    assert_equal McpServer.gallery_attributes(:gmail)[:oauth_scope], gmail.oauth_scope
    assert_equal 1, mine(:calendar).size
    assert_equal 1, mine(:drive).size
    assert_empty @revoked, "the grant Gmail held is the one it holds now, not revoked"
  end

  test "replacing a signed-in Gmail through the one sign-in pauses its inbox and ends its reply grants" do
    agent = @workspace.agents.first || @user.start_agent("Desk")
    gmail = @workspace.mcp_servers.create!(**McpServer.gallery_attributes(:gmail), user: @user, name: "gmail",
      oauth_tokens: { "access_token" => "old-access", "refresh_token" => "old-refresh", "scope" => scopes(:gmail).join(" ") })
    inbox = agent.create_gmail_inbox!(mcp_server: gmail, enabled_by: @user, mailbox: "desk@example.test", history_id: "1", enabled: true)
    gmail.gmail_reply_grants.create!(agent: agent, address: "pat@example.test")

    connect_google(:gmail, :calendar, access: "new-access", refresh: "new-refresh")

    assert_equal "new-access", gmail.reload.oauth_tokens["access_token"]
    assert_not inbox.reload.enabled?, "the bundle sign-in may be another account: its inbox waits to be turned on again"
    assert_empty gmail.gmail_reply_grants
  end

  test "a callback with any other state connects nothing and asks Google for nothing, and the real one still works" do
    query = start_google
    stub_token

    come_back(query.merge("state" => query.fetch("state").succ))

    assert_redirected_to connectors_path
    assert_equal DOESNT_MATCH, flash[:alert]
    assert_not_requested :post, TOKEN
    assert_empty %i[ gmail calendar drive ].flat_map { mine(it) }

    come_back(query)
    assert_requested :post, TOKEN, times: 1
    assert mine(:gmail).sole.signed_in?
  end

  test "Google's answer replayed is refused: the sign-in is used once" do
    query = start_google
    stub_token
    come_back(query)
    assert mine(:gmail).sole.signed_in?

    stub_token(access: "replayed-access")
    come_back(query)

    assert_redirected_to connectors_path
    assert_equal DOESNT_MATCH, flash[:alert]
    assert_requested :post, TOKEN, times: 1
    assert_equal "synthetic-access", mine(:gmail).sole.oauth_tokens["access_token"]
  end

  test "when her own-app connectors already cover every service granted, nothing is connected and the unused grant ends at Google" do
    own = own_app_gmail

    perform_enqueued_jobs(only: GoogleGrantRevokeJob) { connect_google(:gmail, refresh: "synthetic-bundle-refresh") }

    assert_redirected_to workspace_connectors_path(@workspace)
    assert_equal NOTHING_TAKEN, flash[:alert]
    assert_equal [ own ], mine(:gmail)
    assert_equal "own-access", own.reload.oauth_tokens["access_token"]
    assert_equal [ "synthetic-bundle-refresh" ], @revoked
  end

  test "when saving fails, nothing is connected or half saved, and the unused grant ends at Google" do
    # Every name a new Calendar could take is another connector's.
    [ "calendar", *(2..9).map { "calendar_#{it}" } ].each { @workspace.mcp_servers.create!(user: @user, name: it, url: "https://mcp.example.test/mcp") }

    perform_enqueued_jobs(only: GoogleGrantRevokeJob) { connect_google(:gmail, :calendar, refresh: "synthetic-bundle-refresh") }

    assert_redirected_to workspace_connectors_path(@workspace)
    assert_equal NOTHING_TAKEN, flash[:alert]
    assert_empty mine(:gmail), "Gmail, made before Calendar failed, is rolled back"
    assert_equal [ "synthetic-bundle-refresh" ], @revoked
  end

  test "a grant nothing took stays at Google while another of her connectors on this app holds it" do
    own_app_gmail
    drive = @workspace.mcp_servers.create!(**McpServer.gallery_attributes(:drive), user: @user, name: "drive",
      oauth_tokens: { "access_token" => "drive-access", "refresh_token" => "drive-refresh", "scope" => scopes(:drive).join(" ") })

    perform_enqueued_jobs(only: GoogleGrantRevokeJob) { connect_google(:gmail) }

    assert_equal NOTHING_TAKEN, flash[:alert]
    assert_empty @revoked, "revoking would sign her Drive out too"
    assert drive.reload.signed_in?
  end

  test "a sign-in coming back after 15 minutes connects nothing and asks Google for nothing" do
    query = start_google
    stub_token

    travel(16.minutes) { come_back(query) }

    assert_equal DOESNT_MATCH, flash[:alert]
    assert_not_requested :post, TOKEN
    assert_empty %i[ gmail calendar drive ].flat_map { mine(it) }
  end

  test "a person who left the workspace meanwhile connects nothing there" do
    shared = Workspace.make(name: "Shared", owner: create_user(name: "Owner", email: "owner@example.test"))
    membership = shared.memberships.create!(user: @user, role: "member")
    query = start_google(shared)
    stub_token

    membership.destroy!
    come_back(query)

    assert_equal DOESNT_MATCH, flash[:alert]
    assert_not_requested :post, TOKEN
    assert_empty shared.mcp_servers.global
  end

  test "Google returning an unrequested scope connects nothing" do
    query = start_google
    stub_request(:post, TOKEN).to_return(headers: { "Content-Type" => "application/json" }, body: {
      access_token: "synthetic-access", refresh_token: "synthetic-refresh", expires_in: 3600, token_type: "Bearer",
      scope: (scopes(:gmail) + [ "https://mail.google.com/" ]).join(" ")
    }.to_json)

    come_back(query)

    assert_redirected_to workspace_connectors_path(@workspace)
    assert_equal McpServer::GoogleBundle::FAILED, flash[:alert]
    assert_empty %i[ gmail calendar drive ].flat_map { mine(it) }
  end

  test "a callback without a valid code connects nothing and asks Google for nothing" do
    query = start_google
    stub_token

    get "/connectors/callback", params: { state: query.fetch("state"), code: "bad code", iss: "https://accounts.google.com" }

    assert_redirected_to workspace_connectors_path(@workspace)
    assert_equal McpServer::GoogleBundle::FAILED, flash[:alert]
    assert_not_requested :post, TOKEN
    assert_empty %i[ gmail calendar drive ].flat_map { mine(it) }
  end

  test "a callback naming another issuer connects nothing and asks Google for nothing" do
    query = start_google
    stub_token

    get "/connectors/callback", params: { state: query.fetch("state"), code: "synthetic-google-code", iss: "https://other.example.test" }

    assert_redirected_to workspace_connectors_path(@workspace)
    assert_equal McpServer::GoogleBundle::FAILED, flash[:alert]
    assert_not_requested :post, TOKEN
    assert_empty %i[ gmail calendar drive ].flat_map { mine(it) }
  end

  test "cancelling at Google says it was cancelled, asks Google for nothing and connects nothing" do
    query = start_google
    stub_token

    get "/connectors/callback", params: { state: query.fetch("state"), error: "access_denied" }

    assert_redirected_to workspace_connectors_path(@workspace)
    assert_equal McpServer::GoogleBundle::CANCELLED, flash[:alert]
    assert_not_requested :post, TOKEN
    assert_empty %i[ gmail calendar drive ].flat_map { mine(it) }
  end

  test "a blocked sign-in at Google explains the block, asks Google for nothing and connects nothing" do
    query = start_google
    stub_token

    get "/connectors/callback", params: { state: query.fetch("state"), error: "admin_policy_enforced" }

    assert_redirected_to workspace_connectors_path(@workspace)
    assert_equal format(McpServer::SIGN_IN_BLOCKED, name: "Google", app: DurableAssistants.config(:app, :name)), flash[:alert]
    assert_not_requested :post, TOKEN
    assert_empty %i[ gmail calendar drive ].flat_map { mine(it) }
  end

  test "take_google_grant refuses a connector unavailable in a self-serve workspace" do
    server = @workspace.mcp_servers.create!(user: @user, name: "custom", url: "https://mcp.example.test/mcp")
    @workspace.update!(self_serve: true)
    server.reload

    problem = assert_raises(McpServer::Unreachable) do
      server.take_google_grant({ "access_token" => "synthetic-access", "refresh_token" => "synthetic-refresh" }, scope: scopes(:gmail).join(" "))
    end

    assert_equal McpServer::SelfServe::UNAVAILABLE, problem.message
    assert_not server.reload.signed_in?
  end

  private
    # Her Gmail on her own Google app, signed in: a grant on the install's app can't renew it.
    def own_app_gmail
      @workspace.mcp_servers.create!(**McpServer.gallery_attributes(:gmail), user: @user, name: "gmail", client_id: "own-google-app",
        oauth_tokens: { "access_token" => "own-access", "refresh_token" => "own-refresh", "scope" => scopes(:gmail).join(" ") })
    end

    def scopes(*kinds) = kinds.flat_map { McpServer.gallery_attributes(it)[:oauth_scope].split }

    def mine(kind) = @workspace.mcp_servers.global.where(user: @user).select { it.google == kind }

    # Starts the one sign-in and comes back from Google having granted only `kinds`; the scopes it asked for.
    def connect_google(*kinds, access: "synthetic-access", refresh: "synthetic-refresh")
      query = start_google
      stub_token(*kinds, access:, refresh:)
      come_back(query)
      query.fetch("scope").split
    end

    # The query of Google's sign-in page it was sent to.
    def start_google(workspace = @workspace)
      post google_bundle_sign_in_path, params: { workspace_id: workspace.id }
      google = URI(response.location)
      assert_equal "https", google.scheme
      assert_equal "accounts.google.com", google.host
      assert_equal "/o/oauth2/v2/auth", google.path
      URI.decode_www_form(google.query).to_h
    end

    def stub_token(*kinds, access: "synthetic-access", refresh: "synthetic-refresh")
      kinds = %i[ gmail calendar drive ] if kinds.empty?
      stub_request(:post, TOKEN).to_return(headers: { "Content-Type" => "application/json" }, body: { access_token: access,
        refresh_token: refresh, expires_in: 3600, token_type: "Bearer", scope: scopes(*kinds).join(" ") }.to_json)
    end

    def come_back(query)
      get "/connectors/callback", params: { state: query.fetch("state"), code: "synthetic-google-code", iss: "https://accounts.google.com" }
    end
end
