require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The connect link's button (POST /connect/google/<token>) keeps the Google start's own guards: only a same-origin
# form on the app's own origin issues a start, and only for the agent its signed link names.
class ConnectGoogleLinkTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    @apps = Rails.application.config.x.connectors[:apps]
    Rails.application.config.x.connectors[:apps] = { google: { client_id: "install-client", client_secret: "synthetic-install-secret" } }
    @user = create_user(name: "LinkOwner", email: "owner@example.com")
    @agent = @user.agents.sole
    @agent.workspace.update!(self_serve: true)
    create_conversation(@agent)
    @other = create_user(name: "OtherOwner", email: "other@example.com").agents.sole
    @path = connect_google_link_path(Agent::GmailConnect.token_for(@agent.reload))
    host! "localhost"
  end

  teardown { Rails.application.config.x.connectors[:apps] = @apps }

  test "a POST with cross-site Fetch Metadata is refused, and no start is made" do
    admitted { post @path, headers: { "Sec-Fetch-Site" => "cross-site" } }

    assert_response :forbidden
    assert_equal 0, GoogleAccountStart.count
  end

  test "a POST to a host other than the app's own is not found, and no start is made" do
    host! "127.0.0.1"
    admitted { post @path, headers: { "Sec-Fetch-Site" => "same-origin" } }

    assert_response :not_found
    assert_equal 0, GoogleAccountStart.count
  end

  test "a same-origin POST on the app's own origin makes exactly one start, for the link's agent, and goes to Google" do
    admitted { post @path, headers: { "Sec-Fetch-Site" => "same-origin" } }

    assert_response :see_other
    assert_equal "accounts.google.com", URI(response.location).host
    start = GoogleAccountStart.sole
    assert_equal @agent, start.mcp_server.conversation.agent
    assert_not_equal @other, start.mcp_server.conversation.agent
    assert start.started_at, "the start is claimed for this browser"
  end

  private
    def admitted(&) = with_setting(:access, :emails, [ @user.email ], &)
end
