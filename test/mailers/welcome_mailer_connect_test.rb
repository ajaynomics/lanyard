require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The welcome email's links to connect anything open her setup page (/setup),
# where all of it is: never Google's sign-in, which refuses an
# account at another address, nor her conversation. Someone signed out signs in
# and lands there, and it opens as well once everything is done.
class WelcomeMailerConnectTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  WORDS = "First, connect your tools so I can get to work:"

  setup do
    install_sidecar_settings
    @connectors = Rails.application.config.x.connectors
    connect_apps google: { client_id: "instance-id", client_secret: "instance-secret" }
    @user = create_user(name: "Robin Lee", email: "robin@example.com")
    @agent = @user.agents.sole
    @agent.workspace.update!(self_serve: true)
    create_conversation(@agent)
  end

  teardown do
    Rails.application.config.x.connectors = @connectors
    remove_sidecar_settings
  end

  test "its connect link is her setup page on her workspace's address, self-serve or not, with a username or none, and no other page of the app" do
    [ true, false ].each do |self_serve|
      [ nil, "robin" ].each do |username|
        @agent.workspace.update!(self_serve: self_serve)
        @user.update!(username: username) if username
        body = welcome

        assert_equal "/setup", URI(link_after(WORDS, body)).path
        assert_equal @agent.workspace.brand.url_options.fetch(:host, WelcomeMailer.default_url_options[:host]), URI(link_after(WORDS, body)).host
        assert_no_match %r{/conversations/|/connect/google/|/google_account_start|/robin/}, body, "self-serve: #{self_serve}, #{username.inspect}"
      end
    end
  end

  test "Google's warning is said beside the button on her setup page, no longer in the email" do
    with_setting(:app, :google_unverified, true) do
      assert_match(/^#{Regexp.escape(WORDS)}\r?\n\S+\/setup\r?\n\r?\nWhat should I take off your plate first\?/, welcome)
      assert_no_match(/Tap “Advanced”/, welcome)
    end
  end

  test "an owner whose address Google wouldn't take still gets her setup link, with nothing to report" do
    @agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(:gmail), user: @user, workspace: @agent.workspace, name: "gmail", enabled: false)
    @user.update_column(:email, "not-an-email")

    assert_no_error_reported { assert link_after(WORDS, welcome) }
  end

  test "signed out, the link asks her to sign in and then opens her setup page, not another" do
    path = URI(link_after(WORDS, welcome)).path
    @user.update!(username: "robin")
    get path
    assert_redirected_to sign_in_path

    sign_in_via_ajent(subject: @user.oidc_sub, email: @user.email, name: @user.name)
    assert_equal setup_path, request.path
    assert_response :success
    assert_select "h1", text: "Say hello to #{@agent.name}."
  end

  test "her setup page still opens once everything on it is done, and goes home once she has no assistant" do
    connect_apps google: { client_id: "instance-id", client_secret: "instance-secret" }, slack: { client_id: "slack-client", client_secret: "slack-secret" }
    @user.update!(username: "robin")
    ApprovalPhone.create!(user: @user, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
    { gmail: "gmail", calendar: "calendar", drive: "drive", slack_web: "slack_web" }.each do |service, name|
      attributes = McpServer.gallery_attributes(service)
      @agent.workspace.mcp_servers.create!(**attributes, user: @user, name: name,
        oauth_tokens: { "access_token" => "made-up", "refresh_token" => "made-up", "scope" => attributes[:oauth_scope], "expires_at" => 1.hour.from_now.to_i })
    end
    @agent.workspace.credentials.create!(kind: "claude_sub", name: "Claude", secret: { "key" => "sk-ant-oat01-#{"b" * 40}" })
    sign_in_via_ajent(subject: @user.oidc_sub, email: @user.email, name: @user.name)

    get setup_path
    assert_response :success
    assert_select "#setup_all_set"
    assert_select "#setup_google button", { text: "Connect Google", count: 0 }
    assert_select "#setup_slack_connected"
    assert_select "a", text: "Start chatting with #{@agent.name}"

    @agent.destroy!
    get setup_path
    assert_redirected_to root_path
  end

  private
    def connect_apps(**apps) = Rails.application.config.x.connectors = @connectors.to_h.merge(apps: apps)

    # Text alone, with no HTML part.
    def welcome
      mail = WelcomeMailer.welcome(@user.reload, Agent.find(@agent.id)) # tenancy-ok: the test's own, read afresh
      assert_not mail.html_part, "the welcome has no HTML part"
      mail.body.to_s
    end

    # The link on the line after its words.
    def link_after(words, body) = body[/^#{Regexp.escape(words)}\r?\n(\S+)/, 1]
end
