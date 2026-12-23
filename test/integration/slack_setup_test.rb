require "test_helper"

# Slack on /setup (setups/_connections, McpServer::SlackSignIn.on_setup): a
# Connect button only where pressing it can work, which signs in through the
# install's Slack app and comes back to /setup, let in or not.
class SlackSetupTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  ACCESS = "https://slack.com/api/oauth.v2.access".freeze
  APP = { client_id: "slack-client", client_secret: "slack-secret" }.freeze

  setup do
    @apps = Rails.application.config.x.connectors[:apps]
    slack_app APP
    sign_in_via_ajent
    @person = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @workspace = @person.starter.workspace
  end

  teardown { Rails.application.config.x.connectors[:apps] = @apps }

  test "Connect Slack goes to Slack's sign-in page and comes back to /setup, which then says it is connected" do
    get setup_path
    assert_select "#setup_slack form[method=post][data-turbo=false] button", text: "Connect Slack"
    assert_select "#setup_slack_connected", 0

    state = press_connect
    connector = @workspace.mcp_servers.sole
    assert_equal [ "slack_web", @person, nil ], [ connector.name, connector.user, connector.conversation_id ]
    stub_request(:post, ACCESS).to_return(body: { ok: true, team: { id: "T1" }, authed_user: { id: "U1", access_token: "xoxp-1", refresh_token: "xoxe-1" } }.to_json)
    assert_enqueued_with(job: McpServerRefreshJob, args: [ connector ]) do
      get connectors_callback_path(state: state, code: "code-1")
    end

    assert_redirected_to setup_path
    assert_equal "Signed in to Slack. Getting it ready…", flash[:notice]
    assert connector.reload.signed_in?
    get setup_path
    assert_select "#setup_slack_connected", text: "Connected: Slack."
    assert_select "#setup_slack button", 0
  end

  test "coming back with an older Slack connection, she is told it is off, and it is still there to turn on" do
    old = @workspace.mcp_servers.create!(name: "slack", user: @person, **McpServer.gallery_attributes(:slack), oauth_tokens: { "access_token" => "old" })
    state = press_connect
    stub_request(:post, ACCESS).to_return(body: { ok: true, team: { id: "T1" }, authed_user: { id: "U1", access_token: "xoxp-1", refresh_token: "xoxe-1" } }.to_json)
    get connectors_callback_path(state: state, code: "code-1")

    assert_redirected_to setup_path
    assert_equal "Signed in to Slack. Getting it ready… Your old Slack connection is off now. You can turn it back on in Connections.", flash[:notice]
    assert_not old.reload.enabled?
    patch connector_path(old), params: { connector: { enabled: "1" } }
    assert old.reload.enabled?
  end

  test "cancelled or refused at Slack, she is back on /setup, told so in plain words, and the button carries on with the same connection" do
    get connectors_callback_path(state: press_connect, error: "access_denied")
    assert_redirected_to setup_path
    assert_equal "You cancelled signing in to Slack, so nothing was connected. You can connect it again here any time.", flash[:alert]

    stub_request(:post, ACCESS).to_return(body: { ok: false, error: "bad_client_secret" }.to_json)
    get connectors_callback_path(state: press_connect, code: "code-1")
    assert_redirected_to setup_path
    assert_match(/\ACould not sign in to Slack: /, flash[:alert])
    assert_no_match(/slack-secret/, flash[:alert])
    assert_equal 1, @workspace.mcp_servers.count
    get setup_path
    assert_select "#setup_slack button", text: "Connect Slack"
  end

  test "someone who signed up herself has the button too, and it connects" do
    @workspace.update!(self_serve: true)
    get setup_path
    assert_select "#setup_slack button", text: "Connect Slack"

    state = press_connect
    stub_request(:post, ACCESS).to_return(body: { ok: true, team: { id: "T1" }, authed_user: { id: "U1", access_token: "xoxp-1", refresh_token: "xoxe-1" } }.to_json)
    get connectors_callback_path(state: state, code: "code-1")
    assert_redirected_to setup_path
    get setup_path
    assert_select "#setup_slack_connected", 1
  end

  test "there is no button where it could not work: no app, half an app, or a connection that isn't hers to finish" do
    [ {}, APP.except(:client_secret), APP.except(:client_id) ].each do |app|
      slack_app app
      assert_no_slack "app settings: #{app.keys}"
      @workspace.update!(self_serve: true)
      assert_no_slack "self-serve, app settings: #{app.keys}"
      @workspace.update!(self_serve: false)
    end
    slack_app APP

    held = slack_connector(enabled: false)
    assert_no_slack "switched off"
    held.update!(oauth_tokens: { "access_token" => "xoxp-1" })
    assert_no_slack "signed in, but switched off"
    held.update!(oauth_tokens: nil)
    teammate = User.create!(oidc_sub: "sub-teammate", email: "teammate@example.test") # tenancy-ok: the test's own person
    @workspace.memberships.create!(user: teammate, role: "member")
    held.update!(enabled: true, user: teammate)
    assert_no_slack "a teammate's, unfinished"
    held.destroy!
    @workspace.mcp_servers.create!(name: "slack_web", user: @person, **McpServer.gallery_attributes(:slack))
    assert_no_slack "the old Slack, unfinished, under the new one's name"
  end

  test "Slack signed in under any name shows as connected; the old Slack does not, and is left as it is" do
    old = @workspace.mcp_servers.create!(name: "slack", user: @person, **McpServer.gallery_attributes(:slack), oauth_tokens: { "access_token" => "old" })
    get setup_path
    assert_select "#setup_slack button", text: "Connect Slack"

    slack_connector(name: "work", oauth_tokens: { "access_token" => "xoxp-1" })
    get setup_path
    assert_select "#setup_slack_connected", 1
    assert_select "#setup_slack button", 0
    assert old.reload.signed_in?
  end

  test "a sign-in started on Connections ends there, and no other return address is followed" do
    [ nil, "https://evil.example/setup", "//evil.example/setup", "#{setup_path}/extra" ].each do |target|
      state = press_connect(return_to: target)
      get connectors_callback_path(state: state, error: "access_denied")
      assert_redirected_to connector_path(@workspace.mcp_servers.sole), target.inspect
    end

    connector = @workspace.mcp_servers.sole
    { "Connections" => -> { press_connect(return_to: nil) },
      "its own page" => -> { post(connector_sign_in_path(connector)); state_sent } }.each do |from, start|
      press_connect # on /setup, and left unfinished
      get connectors_callback_path(state: start.call, error: "access_denied")
      assert_redirected_to connector_path(connector), "a later sign-in, from #{from}"
    end
  end

  test "two sign-ins under way: the one started elsewhere ends on its own page, not on /setup" do
    other = slack_connector(name: "work")
    post connector_sign_in_path(other)
    elsewhere = state_sent
    press_connect

    get connectors_callback_path(state: elsewhere, error: "access_denied")
    assert_redirected_to connector_path(other)
  end

  private
    def slack_app(app) = Rails.application.config.x.connectors[:apps] = { slack: app }

    def slack_connector(name: "slack_web", **attributes)
      @workspace.mcp_servers.create!(name: name, user: @person, **McpServer.gallery_attributes(:slack_web), **attributes)
    end

    # The button's own form, pressed: the state Slack's page is sent.
    def press_connect(return_to: setup_path)
      post connectors_path(workspace_id: @workspace.id), params: { connector: { name: "slack_web", gallery: "slack_web" }, return_to: return_to }.compact
      state_sent
    end

    def state_sent
      page = URI(response.location)
      assert_equal "slack.com", page.host
      URI.decode_www_form(page.query).to_h.fetch("state")
    end

    def assert_no_slack(why)
      get setup_path
      assert_response :success
      assert_select "#setup_slack", 0, why
    end
end
