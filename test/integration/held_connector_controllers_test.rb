require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Each of these pages refuses a held connector (McpServer::Held) itself: the
# request passes every other check while the member is in the workspace, and
# only their leaving turns it away.
class HeldConnectorControllersTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  GOOGLE = { client_id: "123456789012-abc.apps.googleusercontent.com", client_secret: "made-up-secret" }.freeze
  TOKENS = { "access_token" => "made-up-access", "refresh_token" => "made-up-refresh", "expires_at" => 1.hour.from_now.to_i }.freeze

  setup do
    @owner = create_user(name: "Owner", email: "owner@example.test")
    @member = create_user(name: "Member", email: "member@example.test")
    @shared = Workspace.make(name: "Shared", owner: @owner)
    @membership = @shared.memberships.create!(user: @member, role: "member")
    @agent = @owner.start_agent("Desk", workspace: @shared)
  end

  test "the owner gets no client secret link once the connector is held" do
    connector = @shared.mcp_servers.create!(user: @member, name: "notes", url: "https://notes.example.test/mcp",
      conversation: @agent.conversation, oauth_client: { "client_id" => "public-client-example" })

    refused_once_held(open_session_for(@owner), :post, connector_client_secret_setup_path(connector), {}, :created)
  end

  test "the owner gets no Google account start link once the connector is held" do
    connector = @shared.mcp_servers.create!(user: @member, name: "gmail", enabled: false, url: McpServer.gallery_attributes(:gmail)[:url],
      oauth_scope: McpServer.gallery_attributes(:gmail)[:oauth_scope], conversation: @agent.conversation,
      oauth_client: { "client_id" => "made-up-client", "client_secret" => "made-up-secret", "token_endpoint_auth_method" => "client_secret_post" })

    refused_once_held(open_session_for(@owner), :post, connector_google_account_start_path(connector), { expected_email: "member@example.test" }, :created)
  end

  test "the owner allows no Gmail replies once the connector is held" do
    with_google_app do
      gmail = @shared.mcp_servers.create!(user: @member, name: "gmail", **McpServer.gallery_attributes(:gmail), refreshed_at: Time.current, oauth_tokens: TOKENS)
      session = open_session_for(@owner)
      params = { gmail_reply_grant: { agent_id: @agent.id, address: "client@example.test" } }

      refused_once_held(session, :post, connector_gmail_reply_grants_path(gmail), params, :see_other)
      assert_equal 1, gmail.gmail_reply_grants.count
    end
  end

  private
    def refused_once_held(session, method, path, params, status)
      session.public_send(method, path, params:)
      session.assert_response status
      @membership.destroy!
      session.public_send(method, path, params:)
      session.assert_response :not_found
    end

    def open_session_for(user)
      open_session.tap do |session|
        mock_ajent_auth(subject: user.oidc_sub, email: user.email, name: user.name)
        session.get "/auth/ajent/callback"
        session.follow_redirect! while session.response.redirect?
      end
    end

    def with_google_app(&)
      with_setting(:connectors, :apps, { google: GOOGLE }, &)
    end
end
