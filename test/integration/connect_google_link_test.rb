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

  # Narrower than Rails' own Sec-Fetch-Site check, which lets same-site through: a sibling subdomain's form starts nothing.
  test "a POST with same-site Fetch Metadata, or none, is refused, and no start is made" do
    [ { "Sec-Fetch-Site" => "same-site" }, {} ].each do |headers|
      admitted { post @path, headers: headers }
      assert_response :forbidden
    end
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

  test "an expired link, from an assistant who can't text, says to ask her for a new one" do
    assert_not @agent.texts?
    travel(30.days) { admitted { get @path } }

    assert_response :gone
    assert_select "p", "This link has expired. Ask #{@agent.name} for a new one."
    assert_no_match(/Text #{@agent.name}/, response.body)
  end

  test "an expired link, from an assistant who texts, says to text her for a new one" do
    with_setting(:voipms, :username, "texts@example.com") do
      with_setting(:voipms, :password, "synthetic-api-password") do
        @agent.update_column(:phone_number, "6475550177")
        assert @agent.texts?
        travel(30.days) { admitted { get @path } }
      end
    end

    assert_response :gone
    assert_select "p", "This link has expired. Text #{@agent.name} for a new one."
  end

  test "a link that names no assistant says to ask her for a new one" do
    admitted { get connect_google_link_path("not-a-token") }

    assert_response :not_found
    assert_select "p", "This link has expired. Ask your assistant for a new one."
  end

  test "an invalid owner address reports and returns nil instead of issuing a start token" do
    @user.update_column(:email, "not-an-email")

    report = assert_error_reported(RuntimeError) do
      assert_nil Agent::GmailConnect.from_token(Agent::GmailConnect.token_for(@agent)).start_token
    end

    assert report.handled
    assert_includes report.error.message, "GoogleAccountStart::InvalidAddress"
    assert_equal({ agent_id: @agent.id }, report.context.except(:rails, :controller, :job))
    assert_not_includes report.error.message, "not-an-email"
  end

  private
    def admitted(&) = with_setting(:access, :emails, [ @user.email ], &)
end
