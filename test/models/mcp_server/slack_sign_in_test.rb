require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# Slack through its Web API with the install's one Slack app (apps: slack),
# signed in as the person with OAuth v2: her user token, its team, and a
# refresh token good once, renewed under McpServer::Renewal's claim.
class McpServer::SlackSignInTest < ActiveSupport::TestCase
  include AgentTestHelper

  ACCESS = "https://slack.com/api/oauth.v2.access".freeze
  SCOPES = YAML.load_file(Rails.root.join("config/slack/app_manifest.yml")).dig("oauth_config", "scopes", "user").freeze
  WORKING = { "access_token" => "xoxp-0", "refresh_token" => "xoxe-0", "signed_in_at" => 2.days.ago.to_i }.freeze

  setup do
    @user = create_user
  end

  test "signing in sends her to Slack's OAuth v2 page with the app, its user scopes comma-separated, the callback and a state" do
    with_slack_app do
      connector = slack_connector
      url = URI(connector.sign_in_url)
      params = URI.decode_www_form(url.query).to_h

      assert_equal "https://slack.com/oauth/v2/authorize", "#{url.scheme}://#{url.host}#{url.path}"
      assert_equal "slack-client", params["client_id"]
      assert_equal SCOPES.sort, params["user_scope"].split(",").sort
      assert_nil params["scope"], "no bot scopes"
      assert_equal McpServer.redirect_uri, params["redirect_uri"]
      assert_equal connector.reload.oauth_state, params["state"]
      assert_not connector.signed_in?
    end
  end

  test "Slack's callback keeps her user token, its rotating refresh token, her team and her id" do
    stub_request(:post, ACCESS).to_return(body: { ok: true, team: { id: "T1", name: "Acme" },
      authed_user: { id: "U1", scope: SCOPES.join(","), access_token: "xoxp-1", token_type: "user", refresh_token: "xoxe-1", expires_in: 43_200 } }.to_json)
    with_slack_app do
      connector = slack_connector
      state = URI.decode_www_form(URI(connector.sign_in_url).query).to_h["state"]

      connector.finish_sign_in("state" => state, "code" => "code-1")

      tokens = connector.reload.oauth_tokens
      assert_equal [ "xoxp-1", "xoxe-1", "user", "T1", "Acme", "U1" ], tokens.values_at("access_token", "refresh_token", "token_type", "team_id", "team_name", "user_id")
      assert_in_delta 12.hours.from_now.to_i, tokens["expires_at"], 5
      assert_nil connector.oauth_state
      assert_requested(:post, ACCESS) do |request|
        form = URI.decode_www_form(request.body).to_h
        form.values_at("code", "client_id", "client_secret", "redirect_uri") == [ "code-1", "slack-client", "slack-secret", McpServer.redirect_uri ]
      end
    end
  end

  test "a new sign-in left unfinished keeps the one that works; finished, it replaces it, once" do
    exchanged = stub_request(:post, ACCESS).to_return(body: { ok: true, team: { id: "T1" }, authed_user: { id: "U1", access_token: "xoxp-1", refresh_token: "xoxe-1" } }.to_json)
    with_slack_app do
      connector = slack_connector(tokens: WORKING)
      state = URI.decode_www_form(URI(connector.sign_in_url).query).to_h["state"]
      assert_equal WORKING, connector.reload.oauth_tokens, "left unfinished, Slack still works"

      connector.finish_sign_in("state" => state, "code" => "code-1")
      assert_equal "xoxp-1", connector.reload.oauth_tokens["access_token"]
      assert_in_delta Time.current, connector.signed_in_at, 1.minute, "signed in now, not when the old one was"

      assert_match "already used", assert_raises(McpServer::Unreachable) { connector.finish_sign_in("state" => state, "code" => "code-1") }.message
      assert_requested exchanged, times: 1
    end
  end

  test "a sign-in she cancels, that lapses, or that Slack refuses connects nothing, keeps the one that works, and never shows the secret" do
    with_slack_app do
      connector = slack_connector(tokens: WORKING)
      started = -> { URI.decode_www_form(URI(connector.sign_in_url).query).to_h["state"] }
      refusal = ->(params) { assert_raises(McpServer::Unreachable) { connector.finish_sign_in(params) }.message }

      assert_match "You cancelled signing in", refusal.("state" => started.call, "error" => "access_denied")
      state = started.call
      travel(11.minutes) { assert_match "expired", refusal.("state" => state, "code" => "code-1") }
      stub_request(:post, ACCESS).to_return(body: { ok: false, error: "bad_client_secret" }.to_json)
      refused = refusal.("state" => started.call, "code" => "code-1")
      assert_match "bad_client_secret", refused
      assert_no_match "slack-secret", refused
      assert_equal WORKING, connector.reload.oauth_tokens
    end
  end

  test "once the new Slack is signed in, her older ones are off, kept with their sign-ins; a teammate's, and any other service, stay on" do
    workspace, thread = @user.personal_workspace, @user.agents.sole.conversation
    teammate = create_user(name: "Tess").tap { workspace.memberships.create!(user: it, role: "member") }
    mine = [ older_slack("slack"), older_slack("thread_slack", conversation: thread) ]
    others = [ older_slack("tess_slack", user: teammate, workspace: workspace),
      @user.mcp_servers.create!(name: "wiki", url: "https://wiki.example.test/mcp") ]

    with_slack_app do
      connector = slack_connector(name: "slack_web")
      sign_in(connector)
      assert_equal [ [ false, "older" ] ] * 2, mine.map { [ it.reload.enabled?, it.oauth_tokens["access_token"] ] }
      assert others.all? { it.reload.enabled? }
      assert_equal mine.map(&:name).sort, connector.switched_off.map(&:name).sort

      mine.first.update!(enabled: true)
      sign_in(connector.reload)
      assert mine.first.reload.enabled?, "one she turned back on stays on when she only signs in again"
    end
  end

  test "a new Slack for one agent turns off only that agent's older one" do
    everyones, its_own = older_slack("slack"), older_slack("thread_slack", conversation: @user.agents.sole.conversation)
    with_slack_app { sign_in(slack_connector(name: "slack_web", conversation: @user.agents.sole.conversation)) }

    assert_equal [ true, false ], [ everyones, its_own ].map { it.reload.enabled? }
  end

  test "her older Slack stays on while the new one isn't signed in: cancelled, or refused by Slack" do
    old = older_slack("slack")
    with_slack_app do
      connector = slack_connector(name: "slack_web")
      assert_raises(McpServer::Unreachable) { connector.finish_sign_in("state" => started(connector), "error" => "access_denied") }
      stub_request(:post, ACCESS).to_return(body: { ok: false, error: "bad_client_secret" }.to_json)
      assert_raises(McpServer::Unreachable) { connector.finish_sign_in("state" => started(connector), "code" => "code-1") }
    end
    assert old.reload.enabled?
  end

  test "an app of the person's own, pasted, signs in in place of the install's; with neither, she is told so" do
    pasted = @user.mcp_servers.create!(name: "own", **McpServer.gallery_attributes(:slack_web), client_id: "own-client", client_secret: "own-secret")
    assert_equal "own-client", URI.decode_www_form(URI(pasted.sign_in_url).query).to_h["client_id"]

    refused = assert_raises(McpServer::Unreachable) { slack_connector.sign_in_url }
    assert_match "slack app, which isn't configured", refused.message
  end

  test "a refresh rotates both tokens, keeps her team, and sends a refresh token only once" do
    refresh = stub_request(:post, ACCESS).with(body: hash_including("grant_type" => "refresh_token", "refresh_token" => "xoxe-1"))
      .to_return(body: { ok: true, access_token: "xoxp-2", refresh_token: "xoxe-2", token_type: "user", expires_in: 43_200, authed_user: { id: "U1" } }.to_json)
    with_slack_app do
      connector = slack_connector(tokens: { "access_token" => "xoxp-1", "refresh_token" => "xoxe-1", "token_type" => "user",
        "team_id" => "T1", "team_name" => "Acme", "user_id" => "U1", "expires_at" => 1.minute.from_now.to_i })

      assert McpServer::Renewal.new(connector).renew
      assert McpServer::Renewal.new(connector.reload).renew

      tokens = connector.reload.oauth_tokens
      assert_equal [ "xoxp-2", "xoxe-2", "T1", "Acme", "U1" ], tokens.values_at("access_token", "refresh_token", "team_id", "team_name", "user_id")
      assert_requested refresh, times: 1
    end
  end

  test "Slack refusing the refresh asks her to sign in again" do
    stub_request(:post, ACCESS).to_return(body: { ok: false, error: "invalid_refresh_token" }.to_json)
    with_slack_app do
      connector = slack_connector(tokens: { "access_token" => "xoxp-1", "refresh_token" => "xoxe-1", "expires_at" => 1.minute.ago.to_i })

      assert_raises(McpServer::SignInNeeded) { McpServer::Renewal.new(connector).renew }
    end
  end

  test "a renewal Slack never answers is reported and its refresh token never sent again; one that never left is kept to send" do
    tokens = { "access_token" => "xoxp-1", "refresh_token" => "xoxe-1", "expires_at" => 30.seconds.from_now.to_i }
    with_slack_app do
      unsent = stub_request(:post, ACCESS).to_raise(Errno::ECONNREFUSED)
      connector = slack_connector(tokens: tokens)
      assert_error_reported { assert McpServer::Renewal.new(connector).renew }
      assert_nil connector.reload.refresh_claim

      lost = unsent.to_raise(Net::ReadTimeout)
      assert_error_reported { assert McpServer::Renewal.new(connector).renew }
      sent = WebMock::RequestRegistry.instance.times_executed(lost.request_pattern)
      assert McpServer::Renewal.new(connector.reload).renew, "the access token still works while it lasts"
      assert_requested lost, times: sent
      travel(1.minute) { assert_raises(McpServer::SignInNeeded) { McpServer::Renewal.new(connector.reload).renew } }
    end
  end

  private
    def slack_connector(tokens: nil, name: "slack", **attributes)
      @user.mcp_servers.create!(name: name, **McpServer.gallery_attributes(:slack_web), oauth_tokens: tokens, **attributes)
    end

    # The gallery's older Slack, on its own MCP server, signed in with an app of the person's.
    def older_slack(name, user: @user, **attributes)
      user.mcp_servers.create!(name: name, **McpServer.gallery_attributes(:slack), client_id: "older-app", client_secret: "older-secret",
        oauth_tokens: { "access_token" => "older" }, **attributes)
    end

    def started(connector) = URI.decode_www_form(URI(connector.sign_in_url).query).to_h["state"]

    def sign_in(connector)
      stub_request(:post, ACCESS).to_return(body: { ok: true, team: { id: "T1" }, authed_user: { id: "U1", access_token: "xoxp-1", refresh_token: "xoxe-1" } }.to_json)
      connector.finish_sign_in("state" => started(connector), "code" => "code-1")
    end

    def with_slack_app
      x = Rails.application.config.x
      saved, x.connectors = x.connectors, x.connectors.to_h.deep_merge(apps: { slack: { client_id: "slack-client", client_secret: "slack-secret" } })
      yield
    ensure
      x.connectors = saved
    end
end
