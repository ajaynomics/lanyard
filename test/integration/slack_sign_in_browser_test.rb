require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Connecting Slack finishes only in a browser signed in to the office it is for
# (#1803): whoever presses Allow at Slack might not be who asked. And until
# Slack has reviewed the app, one told by Slack to slow down says so rather
# than wait or keep trying.
class SlackSignInBrowserTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  API = "https://slack.com/api".freeze
  ACCESS = "#{API}/oauth.v2.access".freeze

  setup do
    install_sidecar_settings
    @apps = Rails.application.config.x.connectors[:apps]
    Rails.application.config.x.connectors[:apps] = { slack: { client_id: "slack-client", client_secret: "slack-secret" } }
    @access = stub_request(:post, ACCESS).to_return(body: { ok: true, team: { id: "T1" },
      authed_user: { id: "U1", access_token: "xoxp-1", refresh_token: "xoxe-1", expires_in: 43_200 } }.to_json)
    sign_in_via_ajent
    @person = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @workspace = @person.starter.workspace
  end

  teardown do
    Rails.application.config.x.connectors[:apps] = @apps
    remove_sidecar_settings
  end

  test "it finishes in the browser signed in as the person who started it" do
    get connectors_callback_path(state: press_connect, code: "code-1")
    assert_redirected_to setup_path
    assert slack.signed_in?
    assert_requested @access, times: 1
  end

  test "a browser signed in to nothing can't finish it: its code is never exchanged, it is told where to, and the right browser still can" do
    state = press_connect
    browser = open_session
    browser.get connectors_callback_path(state: state, code: "code-1")
    assert_equal 400, browser.response.status
    assert_includes browser.response.body, "Slack connects only in the browser where you’re signed in to"
    assert_not_connected

    get connectors_callback_path(state: state, code: "code-1")
    assert slack.signed_in?
  end

  test "a browser signed in to another office can't finish it" do
    state = press_connect
    stranger = create_user(name: "Tess")
    reset! # another browser
    sign_in_via_ajent(subject: stranger.oidc_sub, email: stranger.email, name: stranger.name)
    get connectors_callback_path(state: state, code: "code-1")
    assert_response :redirect
    assert_match(/doesn’t match one you started/, flash[:alert])
    assert_not_connected
  end

  # An app Slack hasn't reviewed reads a conversation once a minute, 15 messages at a time.
  test "a read Slack puts off goes to Slack once, waits for nothing, and is answered in words she can be told" do
    connect_slack
    read = stub_request(:post, "#{API}/conversations.history").to_return(status: 429, headers: { "Retry-After" => "58" })
    result = without_waiting { @connector.call_tool("read_conversation", { "channel" => "C1" }) }
    assert_requested read, times: 1
    assert_equal [ true, 58 ], result["structuredContent"].values_at("rate_limited", "retry_after_seconds")
    assert_match(/\ASlack is limiting how often this can be read\./, result.dig("structuredContent", "guidance"))
  end

  test "a short hold is waited out once, and Slack holding it back again ends the call: two tries, never a third" do
    connect_slack
    read = stub_request(:post, "#{API}/conversations.history").to_return(status: 429, headers: { "Retry-After" => "2" })
    waited = []
    result = without_waiting(waited) { @connector.call_tool("read_conversation", { "channel" => "C1" }) }
    assert_requested read, times: 2
    assert_equal [ 2 ], waited
    assert result.dig("structuredContent", "rate_limited")
  end

  private
    # The Connect button's form on /setup, pressed: the state Slack's page is sent.
    def press_connect
      post connectors_path(workspace_id: @workspace.id), params: { connector: { name: "slack_web", gallery: "slack_web" }, return_to: setup_path }
      page = URI(response.location)
      assert_equal "slack.com", page.host
      URI.decode_www_form(page.query).to_h.fetch("state")
    end

    def slack = @workspace.mcp_servers.find_by!(name: "slack_web")

    def assert_not_connected
      assert_empty @workspace.mcp_servers.reload.select { it.slack? && it.signed_in? }
      assert_not_requested @access
    end

    def connect_slack
      @connector = @workspace.mcp_servers.create!(name: "slack_web", user: @person, **McpServer.gallery_attributes(:slack_web), tools: McpServer::Slack::TOOLS,
        oauth_tokens: { "access_token" => "xoxp-1", "refresh_token" => "xoxe-1", "expires_at" => 1.hour.from_now.to_i, "team_id" => "T1" })
    end

    def without_waiting(waited = [])
      wait = DurableAssistants::Slack.method(:wait)
      DurableAssistants::Slack.define_singleton_method(:wait) { |seconds| waited << seconds }
      yield
    ensure
      DurableAssistants::Slack.define_singleton_method(:wait, wait)
      DurableAssistants::Slack.singleton_class.send(:private, :wait)
    end
end
