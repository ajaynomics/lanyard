require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# What Google is asked for across every OAuth path in the app: the CASA filing
# covers exactly gmail.modify, drive, calendar.events, calendar.calendarlist.readonly,
# openid and email — and never Chat, drive.file, gmail.readonly or gmail.compose.
class GoogleScopesTest < ActiveSupport::TestCase
  include AgentTestHelper

  GOOGLE = "https://www.googleapis.com/auth/"
  FULL_DRIVE = "#{GOOGLE}drive".freeze
  CASA_SCOPES = %w[
    https://www.googleapis.com/auth/gmail.modify
    https://www.googleapis.com/auth/drive
    https://www.googleapis.com/auth/calendar.events
    https://www.googleapis.com/auth/calendar.calendarlist.readonly
    openid
    email
  ].sort.freeze
  OTHER_RESTRICTED_DRIVE = %w[ drive.readonly drive.metadata drive.metadata.readonly drive.photos.readonly drive.scripts
    drive.activity drive.activity.readonly drive.meet.readonly ].map { "#{GOOGLE}#{it}" }.freeze

  test "the gallery's Gmail asks for one scope, gmail.modify, with no env override" do
    assert_equal [ "#{GOOGLE}gmail.modify" ], scope(:gmail)
    assert_equal "#{GOOGLE}gmail.modify", McpServer::GmailGrant::SEARCH_SCOPE
    assert_not_includes Rails.root.join("config/connectors.yml").read, "gmail_scope"
    assert_not_includes Rails.root.join(".env.example").read, "CONNECTORS__GMAIL_SCOPE"
  end

  test "the gallery's Drive asks for exactly all of Drive, and no gallery entry asks for any other restricted Drive scope" do
    assert_equal [ FULL_DRIVE ], scope(:drive)
    assert_nil gallery[:drive_full]

    asked = gallery.to_h { |key, entry| [ key, entry[:scope].to_s.split ] }
    assert_empty asked.transform_values { it & OTHER_RESTRICTED_DRIVE }.compact_blank
  end

  test "Google Chat uses only a person's own OAuth app, refuses the install's app or no client, and a legacy row stays unavailable" do
    assert_nil gallery.dig(:chat, :app)
    assert gallery.dig(:chat, :own_client)

    owner = create_user(name: "Chat Retired", email: "chat.retired@example.test")
    conversation = owner.agents.sole.conversation

    fresh = owner.personal_workspace.mcp_servers.new(user: owner, name: "new_chat",
      url: "https://chatmcp.googleapis.com/mcp/v1", oauth_scope: "#{GOOGLE}chat.spaces.readonly")
    assert_not fresh.valid?

    existing = owner.personal_workspace.mcp_servers.new(user: owner, name: "chat",
      url: "https://chatmcp.googleapis.com/mcp/v1", oauth_app: "google",
      oauth_scope: "#{GOOGLE}chat.spaces.readonly",
      oauth_tokens: { "access_token" => "synthetic-token", "scope" => "#{GOOGLE}chat.spaces.readonly" })
    existing.save!(validate: false)

    assert_equal :chat, existing.google
    assert existing.unavailable_chat?
    assert_equal "unavailable", existing.status
    assert_equal "unavailable", existing.status(conversation)
    assert_empty existing.listing
    assert_not existing.usable_by?(conversation)
    assert_nil GoogleAccountStart.grant_scope(existing)
    assert_nil GoogleAccountStart.gallery_start_scope(existing)
    assert_raises(McpServer::Unreachable) { existing.sign_in_url }
    assert_raises(McpServer::Unreachable) { existing.finish_sign_in("code" => "synthetic", "state" => "synthetic") }
    assert_raises(Tool::Refusal) { existing.call_tool("list_spaces", {}) }
    assert_nothing_raised { existing.refresh }
    assert_equal "unavailable", existing.reload.status
  end

  test "self-serve connects Gmail, Calendar and Drive, each at the gallery's scope, and beside Google only Slack" do
    assert_equal %i[ gmail calendar drive slack_web ], McpServer::SelfServe::CONNECTS
  end

  test "the union of every Google OAuth scope the app can ever request equals the exact CASA set" do
    owner = create_user(name: "Casa Union", email: "casa.union@example.test")
    workspace = owner.personal_workspace
    conversation = owner.agents.sole.conversation

    requested = []
    # 1. Every Google entry using the install's Google app in config/connectors.yml
    gallery.each_value do |entry|
      requested.concat(entry[:scope].to_s.split) if entry[:app] == "google"
    end
    # 2. Agent-bound Gmail grant scope
    requested.concat(McpServer::GmailGrant::SEARCH_SCOPE.split)
    # 3. Every Google connector kind through ordinary sign_in_url, GoogleAccountStart & McpServer::SelfServe
    with_google_app do
      %i[ gmail calendar drive ].each do |kind|
        serve_google(URI(McpServer.gallery_attributes(kind).fetch(:url)).host)
        connector = workspace.mcp_servers.create!(**McpServer.gallery_attributes(kind), user: owner, name: kind.to_s)
        requested.concat(query_scopes(connector.sign_in_url))
        requested.concat(GoogleAccountStart.grant_scope(connector).to_s.split)
        requested.concat(GoogleAccountStart.gallery_start_scope(connector).to_s.split)
      end
      # A legacy signed-out Gmail connector with stale readonly/compose scope upgrades to gmail.modify on sign_in_url.
      stale = workspace.mcp_servers.create!(**McpServer.gallery_attributes(:gmail), user: owner, name: "stale_gmail",
        oauth_scope: "#{GOOGLE}gmail.readonly #{GOOGLE}gmail.compose")
      requested.concat(query_scopes(stale.sign_in_url))
      assert_nil GoogleAccountStart.grant_scope(workspace.mcp_servers.new(**McpServer.gallery_attributes(:gmail),
        user: owner, name: "stale_start", oauth_scope: "#{GOOGLE}gmail.readonly"))
    end

    workspace.update!(self_serve: true)
    %i[ gmail calendar drive ].each do |kind|
      connector = workspace.mcp_servers.new(**McpServer.gallery_attributes(kind), user: owner, name: "ss_#{kind}")
      requested.concat(connector.self_serve_oauth_scope.to_s.split)
    end
    # 4. Agent-bound Gmail grant connector through GoogleAccountStart & McpServer::SelfServe
    grant = conversation.mcp_servers.new(**McpServer.gallery_attributes(:gmail), user: owner, name: "grant",
      oauth_scope: McpServer::GmailGrant::SEARCH_SCOPE,
      gmail_grant: { "agent_id" => owner.agents.sole.id, "conversation_id" => conversation.id,
        "workspace_id" => workspace.id, "email" => owner.email })
    requested.concat(GoogleAccountStart.grant_scope(grant).to_s.split)
    requested.concat(grant.self_serve_oauth_scope.to_s.split)
    # 5. Callback union allowlist (normalizing userinfo.email back to email)
    requested.concat(GoogleAccountStart.gallery_google_scopes.map { it == DurableAssistants::Google::AccountGrant::EMAIL_SCOPE ? "email" : it })

    assert_equal CASA_SCOPES, requested.uniq.sort
  end

  private
    def gallery = DurableAssistants.config(:connectors, :gallery)
    def scope(key) = gallery.dig(key, :scope).split
    def query_scopes(url) = Rack::Utils.parse_query(URI(url).query).fetch("scope").split

    def with_google_app
      apps = Rails.application.config.x.connectors[:apps]
      Rails.application.config.x.connectors[:apps] = apps.merge(google: { client_id: "instance-id", client_secret: "synthetic-secret" })
      yield
    ensure
      Rails.application.config.x.connectors[:apps] = apps
    end

    def serve_google(host)
      stub_request(:post, "https://#{host}/mcp/v1").to_return(status: 401, headers: {
        "WWW-Authenticate" => %(Bearer resource_metadata="https://#{host}/.well-known/oauth-protected-resource") })
      stub_request(:get, "https://#{host}/.well-known/oauth-protected-resource")
        .to_return(headers: { "Content-Type" => "application/json" },
          body: { resource: "https://#{host}/mcp/v1", authorization_servers: [ "https://accounts.google.com" ] }.to_json)
      stub_request(:get, "https://accounts.google.com/.well-known/oauth-authorization-server")
        .to_return(headers: { "Content-Type" => "application/json" },
          body: { issuer: "https://accounts.google.com", authorization_endpoint: "https://accounts.google.com/o/oauth2/v2/auth",
            token_endpoint: "https://oauth2.googleapis.com/token", code_challenge_methods_supported: [ "S256" ] }.to_json)
    end
end
