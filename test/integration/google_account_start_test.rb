require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class GoogleAccountStartTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  EXPECTED = "expected-mailbox@example.com"
  CODE = "synthetic-google-code"
  ACCESS = "synthetic-new-access"
  REFRESH = "synthetic-new-refresh"
  START = "/google_account_start"
  CALLBACK = "/connectors/callback"
  SCOPE = "https://www.googleapis.com/auth/gmail.modify"
  PROFILE = "https://gmail.googleapis.com/gmail/v1/users/me/profile"
  TOKEN = "https://oauth2.googleapis.com/token"
  USER_INFO = "https://openidconnect.googleapis.com/v1/userinfo"
  EMAIL_SCOPE = "https://www.googleapis.com/auth/userinfo.email"
  OLD = { "access_token" => "synthetic-old-access", "refresh_token" => "synthetic-old-refresh", "signed_in_at" => 1 }.freeze
  FETCH = { "Sec-Fetch-Site" => "same-origin", "Origin" => "null" }.freeze

  setup do
    @owner = create_user(name: "GoogleSetupOwner", email: "operator@example.com")
    @connector = make_connector("first_gmail")
    @visitor = outside_browser
    sign_in_via_ajent(subject: @owner.oidc_sub, email: @owner.email, name: @owner.name)
  end

  test "a link is the start page with its one-use token as the fragment" do
    link = URI(GoogleAccountStart.url(@connector, by: @owner, issued_email: @owner.email, expected_email: EXPECTED))
    assert_equal [ "http://localhost", START, nil ], [ link.origin, link.path, link.query ]
    assert_equal @connector, GoogleAccountStart.preview_connector(GoogleAccountStart.preview_digest(link.fragment))
  end

  test "signed-out start exchanges the code and checks Gmail before saving only the matched grant, still disabled" do
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output)
    previous = [ Rails.logger, ActionController::Base.logger, ActiveRecord::Base.logger ]
    Rails.logger = ActionController::Base.logger = ActiveRecord::Base.logger = logger
    token = issue
    @visitor.get START
    assert_equal 200, @visitor.response.status
    assert_equal "no-referrer", @visitor.response.headers["Referrer-Policy"]
    assert_equal "no-store", @visitor.response.headers["Cache-Control"]
    assert_not_includes @visitor.response.body, token
    assert_nil Nokogiri::HTML(@visitor.response.body).at_css("#google-account-start-submit")["name"]
    @visitor.post START, params: { start_token: token, preview: "1" }, headers: FETCH.merge("Accept" => "text/plain")
    assert_equal 204, @visitor.response.status
    assert_empty @visitor.response.body
    authorization = start(token)
    assert_equal "https://accounts.google.com/o/oauth2/v2/auth", authorization.to_s.split("?").first
    query = URI.decode_www_form(authorization.query).to_h
    assert_equal SCOPE, query.fetch("scope")
    assert_equal "S256", query.fetch("code_challenge_method")
    assert_equal "http://localhost#{CALLBACK}", query.fetch("redirect_uri")
    exchange = exchange_stub(query)
    profile = stub_request(:get, PROFILE).with(headers: { "Authorization" => "Bearer #{ACCESS}" }).to_return do
      assert_equal OLD, @connector.reload.oauth_tokens, "the new grant is not stored during identity inspection"
      { body: { emailAddress: EXPECTED }.to_json }
    end
    callback(query.fetch("state"))
    assert_equal 200, @visitor.response.status
    assert_includes @visitor.response.body, "The requested account matched. The connector is still turned off. You can close this page."
    assert_equal "no-referrer", @visitor.response.headers["Referrer-Policy"]
    assert_equal "no-store", @visitor.response.headers["Cache-Control"]
    assert_requested exchange, times: 1
    assert_requested profile, times: 1
    assert_equal ACCESS, @connector.reload.oauth_tokens["access_token"]
    assert_equal REFRESH, @connector.oauth_tokens["refresh_token"]
    assert_equal "ordinary-state", @connector.oauth_state
    assert_equal({ "ordinary" => true }, @connector.oauth_pending)
    assert_not @connector.enabled?
    @visitor.get "/connectors"
    assert @visitor.response.redirect?, "the callback did not sign the recipient in to the app"
    callback(query.fetch("state"))
    assert_equal 410, @visitor.response.status
    @visitor.post START, params: { start_token: token }, headers: FETCH
    assert_equal 410, @visitor.response.status
    assert_requested exchange, times: 1
    assert_includes output.string, "[FILTERED]"
    [ token, query.fetch("state"), CODE, EXPECTED, ACCESS, REFRESH, "synthetic-client-secret" ].each do |secret|
      assert_not_includes output.string, secret
      assert_not_includes @visitor.response.body, secret
    end
  ensure
    Rails.logger, ActionController::Base.logger, ActiveRecord::Base.logger = previous if previous
  end

  test "Calendar and Drive starts ask for identity and save only a verified matching account" do
    %i[ calendar drive ].each_with_index do |kind, index|
      @connector.update!(**McpServer.gallery_attributes(kind), oauth_tokens: OLD)
      scope = @connector.oauth_scope
      query = URI.decode_www_form(start(issue).query).to_h
      assert_equal "#{scope} openid email", query.fetch("scope")
      exchange_stub(query, scope: "#{scope} openid #{EMAIL_SCOPE}")
      info = stub_request(:get, USER_INFO).with(headers: { "Authorization" => "Bearer #{ACCESS}" })
      rejected = info.to_return(body: { email: EXPECTED, email_verified: false, sub: "google-subject" }.to_json)
      callback(query.fetch("state"))
      assert_equal 422, @visitor.response.status
      assert_requested rejected, times: 2 * index + 1
      assert_equal OLD, @connector.reload.oauth_tokens

      query = URI.decode_www_form(start(issue).query).to_h
      exchange_stub(query, scope: "#{scope} openid email #{EMAIL_SCOPE}")
      verified = info.to_return(body: { email: EXPECTED, email_verified: true, sub: "google-subject" }.to_json)
      callback(query.fetch("state"))
      assert_equal 200, @visitor.response.status
      assert_requested verified, times: 2 * index + 2
      assert_equal ACCESS, @connector.reload.oauth_tokens["access_token"]
      assert_equal scope, @connector.oauth_scope
      assert_not @connector.enabled?
    end
    assert_not_requested :get, PROFILE
  end

  test "in a self-serve workspace, Gmail, Calendar and Drive starts ask for the narrowed scopes, and Chat gets none" do
    @owner.personal_workspace.update!(self_serve: true)
    @connector.update!(oauth_scope: McpServer.gallery_attributes(:gmail)[:oauth_scope])
    query = URI.decode_www_form(start(issue).query).to_h
    assert_equal McpServer.gallery_attributes(:gmail)[:oauth_scope], query.fetch("scope"), "an earlier Gmail asks again at the gallery's Gmail value"

    @connector.update!(**McpServer.gallery_attributes(:calendar))
    query = URI.decode_www_form(start(issue).query).to_h
    assert_equal "#{McpServer.gallery_attributes(:calendar)[:oauth_scope]} openid email", query.fetch("scope")

    @connector.update!(**McpServer.gallery_attributes(:drive))
    query = URI.decode_www_form(start(issue).query).to_h
    assert_equal "https://www.googleapis.com/auth/drive openid email", query.fetch("scope")

    @connector.assign_attributes(url: "https://chatmcp.googleapis.com/mcp/v1", oauth_scope: "https://www.googleapis.com/auth/chat.spaces.readonly")
    @connector.save!(validate: false)
    post connector_google_account_start_path(@connector), params: { expected_email: EXPECTED }
    assert_response :not_found
  end

  test "a mismatched provider email and a provider error preserve all ordinary OAuth state and the old grant" do
    original = @connector.reload.attributes
    query = URI.decode_www_form(start(issue).query).to_h
    exchange_stub(query)
    profile_stub("different-mailbox@example.com")
    callback(query.fetch("state"))
    assert_equal 422, @visitor.response.status
    assert_equal original, @connector.reload.attributes
    assert_not_includes @visitor.response.body, "different-mailbox@example.com"

    query = URI.decode_www_form(start(issue).query).to_h
    @visitor.get CALLBACK, params: { state: query.fetch("state"), error: "access_denied", error_description: "synthetic provider message" }
    assert_equal 422, @visitor.response.status
    assert_not_includes @visitor.response.body, "synthetic provider message"
    assert_equal original, @connector.reload.attributes

    query = URI.decode_www_form(start(issue).query).to_h
    @visitor.get CALLBACK, params: { state: query.fetch("state"), error: "admin_policy_enforced", error_description: "synthetic provider message" }
    assert_equal 422, @visitor.response.status, "a Workspace that blocks the app gets the plain failed page"
    assert_select Nokogiri::HTML(@visitor.response.body), "h1", "Google account not connected"
    assert_not_includes @visitor.response.body, "synthetic provider message"
    assert_equal original, @connector.reload.attributes
  end

  test "a link or callback past expiry, or a superseded attempt, cannot change the connector" do
    original = @connector.reload.attributes
    first = issue
    second = issue
    @visitor.post START, params: { start_token: first }, headers: FETCH
    assert_equal 410, @visitor.response.status
    state = URI.decode_www_form(start(second).query).to_h.fetch("state")
    travel 15.minutes + 1.second
    callback(state)
    assert_equal 410, @visitor.response.status
    expired = issue
    travel 15.minutes + 1.second
    @visitor.post START, params: { start_token: expired }, headers: FETCH
    assert_equal 410, @visitor.response.status
    assert_equal original, @connector.reload.attributes
    assert_not_requested :post, TOKEN
  end

  # Narrower than Rails' own Sec-Fetch-Site check (:header_only lets same-site through, and a missing header
  # on plain HTTP): only a form on the app's own origin starts a Google sign-in, never a sibling subdomain's.
  test "a same-site POST, or one with no Fetch Metadata, starts nothing" do
    token = issue
    [ { "Sec-Fetch-Site" => "same-site", "Origin" => "null" }, { "Origin" => "null" } ].each do |headers|
      @visitor.post START, params: { start_token: token }, headers: headers
      assert_equal 403, @visitor.response.status, headers.inspect
    end
    assert_equal "accounts.google.com", start(token).host, "the token is still unused"
  end

  # The start page's policy, directive by directive: only its own scripts, styles and fonts, its own preview fetch
  # on the page alone, and a form that goes only to itself or Google.
  test "the start page, its POST and its callback each send the page's Content-Security-Policy" do
    base = { "default-src" => %w[ 'none' ], "script-src" => %w[ 'self' ], "style-src" => %w[ 'self' 'unsafe-inline' ],
      "img-src" => %w[ 'self' ], "font-src" => %w[ 'self' ], "form-action" => %w[ 'self' https://accounts.google.com ], "base-uri" => %w[ 'none' ],
      "frame-ancestors" => %w[ 'none' ] }
    @visitor.get START
    assert_equal base.merge("connect-src" => %w[ 'self' ]), directives(@visitor.response)
    @visitor.post START, params: { start_token: issue, preview: "1" }, headers: FETCH.merge("Accept" => "text/plain")
    assert_equal base, directives(@visitor.response)
    callback("gstart.#{"a" * 43}") # well formed, so the route admits it, but issued to no one
    assert_equal 410, @visitor.response.status
    assert_equal base, directives(@visitor.response)
  end

  test "cross-site POST, a different browser, wrong host, and swapped codes cannot complete another start" do
    other_connector = make_connector("second_gmail")
    first = issue
    @visitor.post START, params: { start_token: first }, headers: { "Sec-Fetch-Site" => "cross-site", "Origin" => "https://other.example" }
    assert_includes [ 403, 422 ], @visitor.response.status
    one = URI.decode_www_form(start(first).query).to_h
    two = URI.decode_www_form(start(issue(other_connector)).query).to_h

    assert_equal 410, outside_browser.get(CALLBACK, params: { state: one.fetch("state"), code: CODE })
    @visitor.head "#{CALLBACK}?#{URI.encode_www_form(state: one.fetch("state"), code: CODE)}"
    assert_equal 405, @visitor.response.status
    @visitor.get CALLBACK, params: { state: one.fetch("state"), code: CODE }, headers: { "Host" => "other.example" }
    assert_equal 404, @visitor.response.status
    assert_not_requested :post, TOKEN

    exchange_stub(one, code: "code-from-first-start")
    rejected = stub_request(:post, TOKEN).with { |request|
      body = URI.decode_www_form(request.body).to_h
      body["code"] == "code-from-first-start" && challenge(body["code_verifier"]) == two.fetch("code_challenge")
    }.to_return(status: 400, body: { error: "invalid_grant" }.to_json)
    callback(two.fetch("state"), code: "code-from-first-start", connector_id: @connector.id)
    assert_requested rejected, times: 1
    assert_equal 422, @visitor.response.status
    assert_equal OLD, other_connector.reload.oauth_tokens
    assert_equal OLD, @connector.reload.oauth_tokens

    profile_stub(EXPECTED)
    callback(one.fetch("state"), code: "code-from-first-start", connector_id: other_connector.id)
    assert_equal 200, @visitor.response.status
    assert_equal OLD, other_connector.reload.oauth_tokens
    assert_equal ACCESS, @connector.reload.oauth_tokens["access_token"]
  end

  test "a connector or issuer change while Google answers prevents any write" do
    one = URI.decode_www_form(start(issue).query).to_h
    exchange_stub(one)
    stub_request(:get, PROFILE).to_return do
      @connector.update!(enabled: true)
      { body: { emailAddress: EXPECTED }.to_json }
    end
    callback(one.fetch("state"))
    assert_equal 410, @visitor.response.status
    assert_equal OLD, @connector.reload.oauth_tokens
    assert @connector.enabled?
    @connector.update!(enabled: false)

    two = URI.decode_www_form(start(issue).query).to_h
    exchange_stub(two)
    stub_request(:get, PROFILE).to_return do
      @owner.update!(oidc_sub: "changed-subject")
      { body: { emailAddress: EXPECTED }.to_json }
    end
    callback(two.fetch("state"))
    assert_equal 410, @visitor.response.status
    assert_equal OLD, @connector.reload.oauth_tokens
    assert_equal "ordinary-state", @connector.oauth_state
  end

  test "an alias cannot forward the outside start or callback including its code and state" do
    query = URI.decode_www_form(start(issue).query).to_h
    with_setting(:app, :redirects, "old.example.com") do
      headers = { "Host" => "old.example.com" }
      @visitor.get START, headers: headers
      assert_equal 404, @visitor.response.status
      @visitor.get CALLBACK, params: { state: query.fetch("state"), code: CODE }, headers: headers
      assert_equal 404, @visitor.response.status
      assert_nil @visitor.response.location
      @visitor.get CALLBACK, params: { state: query.fetch("state"), code: CODE },
        headers: headers.merge("X-Forwarded-Host" => "localhost")
      assert_equal 404, @visitor.response.status
      assert_nil @visitor.response.location
      @visitor.get "/connectors", headers: headers
      assert_equal "http://localhost/connectors", @visitor.response.location
    end
    assert_not_requested :post, TOKEN
  end

  test "a Gmail start at the gallery's value asks for exactly gmail.modify, saves that grant, and refuses one Google narrowed" do
    modify = McpServer.gallery_attributes(:gmail)[:oauth_scope]
    assert_equal "https://www.googleapis.com/auth/gmail.modify", modify
    @connector.update!(oauth_scope: modify)

    query = URI.decode_www_form(start(issue).query).to_h
    assert_equal modify, query.fetch("scope")
    narrowed = exchange_stub(query, scope: "https://www.googleapis.com/auth/gmail.readonly")
    callback(query.fetch("state"))
    assert_equal 422, @visitor.response.status, "a grant narrower than asked is not saved"
    assert_requested narrowed
    assert_equal OLD, @connector.reload.oauth_tokens

    query = URI.decode_www_form(start(issue).query).to_h
    exchange_stub(query, scope: modify)
    stub_request(:get, PROFILE).to_return(body: { emailAddress: EXPECTED }.to_json)
    callback(query.fetch("state"))
    assert_equal 200, @visitor.response.status
    assert_equal [ ACCESS, modify ], @connector.reload.oauth_tokens.values_at("access_token", "scope")
  end

  test "a different issuer, expanded scopes, or malformed profile cannot replace a grant" do
    state = URI.decode_www_form(start(issue).query).to_h.fetch("state")
    @visitor.get CALLBACK, params: { state: state, code: CODE, iss: "https://other.example" }
    assert_equal 422, @visitor.response.status
    assert_not_requested :post, TOKEN

    query = URI.decode_www_form(start(issue).query).to_h
    extra_scope = exchange_stub(query, scope: "#{SCOPE} openid email")
    callback(query.fetch("state"))
    assert_equal 422, @visitor.response.status
    assert_requested extra_scope
    assert_not_requested :get, PROFILE

    query = URI.decode_www_form(start(issue).query).to_h
    exchange_stub(query)
    stub_request(:get, PROFILE).to_return(status: 502, body: "malformed provider message")
    start_record = @connector.google_account_starts.order(:id).last
    report = assert_error_reported(RuntimeError) { callback(query.fetch("state")) }
    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Google::Error"
    assert_equal({ google_account_start_id: start_record.id, mcp_server_id: @connector.id },
      report.context.slice(:google_account_start_id, :mcp_server_id))
    [ CODE, ACCESS, REFRESH, "malformed provider message" ].each { assert_not_includes report.inspect, it }
    assert_equal 422, @visitor.response.status
    assert_not_includes @visitor.response.body, "malformed provider message"
  end

  test "only the workspace owner or connector creator can issue for a disabled eligible conversation connector" do
    workspace = Workspace.create!(name: "Synthetic shared workspace")
    owner = create_user(name: "SharedOwner", email: "member@example.com")
    outsider = create_user(name: "NotCreator", email: "other@example.com")
    workspace.memberships.create!(user: owner, role: :owner)
    workspace.memberships.create!(user: @owner, role: :member)
    workspace.memberships.create!(user: outsider, role: :member)
    conversation = @owner.start_agent("Synthetic", workspace: workspace).conversation
    connector = workspace.mcp_servers.create!(@connector.attributes.slice("url", "oauth_scope", "oauth_client").merge(
      user: @owner, name: "shared_gmail", enabled: false, conversation: conversation))
    issue(connector)
    sign_in_via_ajent(subject: owner.oidc_sub, email: owner.email, name: owner.name)
    issue(connector)
    sign_in_via_ajent(subject: outsider.oidc_sub, email: outsider.email, name: outsider.name)
    post connector_google_account_start_path(connector), params: { expected_email: EXPECTED }
    assert_response :not_found

    sign_in_via_ajent(subject: @owner.oidc_sub, email: @owner.email, name: @owner.name)
    connector.update!(enabled: true)
    post connector_google_account_start_path(connector), params: { expected_email: EXPECTED }
    assert_response :not_found
    connector.update!(enabled: false, url: "https://calendarmcp.googleapis.com/mcp/v1",
      oauth_scope: "https://www.googleapis.com/auth/calendar.events")
    post connector_google_account_start_path(connector), params: { expected_email: EXPECTED }
    assert_response :not_found
  end

  test "private start pages and callbacks never go into visit analytics" do
    track_bots, Ahoy.track_bots = Ahoy.track_bots, true
    assert_no_difference -> { Ahoy::Visit.count } do
      @visitor.get START
      assert_equal 200, @visitor.response.status
      @visitor.get CALLBACK, params: { state: "gstart.#{"s" * 43}", code: CODE }
      assert_equal 410, @visitor.response.status
      issue
    end
  ensure
    Ahoy.track_bots = track_bots
  end

  test "honors the configured web client authentication method" do
    @connector.update!(oauth_client: @connector.oauth_client.merge("token_endpoint_auth_method" => "client_secret_basic"))
    query = URI.decode_www_form(start(issue).query).to_h
    exchange = stub_request(:post, TOKEN).with(basic_auth: [ "synthetic-client-id", "synthetic-client-secret" ]) do |request|
      body = URI.decode_www_form(request.body).to_h
      body["code"] == CODE && challenge(body["code_verifier"]) == query.fetch("code_challenge") &&
        body.keys.exclude?("client_id") && body.keys.exclude?("client_secret")
    end.to_return(body: { access_token: ACCESS, refresh_token: REFRESH, expires_in: 3600, token_type: "Bearer", scope: SCOPE }.to_json)
    profile_stub(EXPECTED)

    callback(query.fetch("state"))

    assert_equal 200, @visitor.response.status
    assert_requested exchange
    refute @connector.reload.enabled?
  end

  test "both callback branches refuse a signed-out request with the wrong state" do
    state = URI.decode_www_form(start(issue).query).to_h.fetch("state")
    wrong_state = state.sub(/.$/) { |last| last == "A" ? "B" : "A" }
    original = @connector.reload.attributes

    @visitor.get CALLBACK, params: { state: "unknown-ordinary-state", code: CODE }
    assert_equal 400, @visitor.response.status
    assert_equal "no-store", @visitor.response.headers["Cache-Control"]

    callback(wrong_state)
    assert_equal 410, @visitor.response.status
    assert_equal "no-store", @visitor.response.headers["Cache-Control"]
    assert_nil @connector.google_account_starts.sole.finished_at
    assert_equal original, @connector.reload.attributes
    assert_not_requested :post, TOKEN
    assert_not_requested :get, PROFILE

    @visitor.get "/connectors"
    assert_equal "/sign_in", URI(@visitor.response.location).path
  end

  test "a validation error saving a grant reports without leaking tokens and refuses the callback" do
    query = URI.decode_www_form(start(issue).query).to_h
    exchange_stub(query)
    profile_stub(EXPECTED)
    start_record = @connector.google_account_starts.sole
    McpServer::Authorization.alias_method :original_save_tokens_for_test, :save_tokens
    McpServer::Authorization.define_method(:save_tokens) { |_tokens| raise ActiveRecord::RecordInvalid.new(McpServer.new) }

    report = assert_error_reported(RuntimeError) do
      callback(query.fetch("state"))
    end

    assert_equal 410, @visitor.response.status
    assert report.handled
    assert_includes report.error.message, "ActiveRecord::RecordInvalid"
    assert_equal({ google_account_start_id: start_record.id, mcp_server_id: @connector.id },
      report.context.except(:rails, :controller, :job))
    assert_not_includes report.inspect, ACCESS
    assert_not_includes report.inspect, REFRESH
    assert_not_includes report.inspect, EXPECTED
  ensure
    if McpServer::Authorization.method_defined?(:original_save_tokens_for_test)
      McpServer::Authorization.alias_method :save_tokens, :original_save_tokens_for_test
      McpServer::Authorization.remove_method :original_save_tokens_for_test
    end
  end

  private
    def make_connector(name)
      @owner.personal_workspace.mcp_servers.create!(user: @owner, name: name, enabled: false,
        url: "https://gmailmcp.googleapis.com/mcp/v1", oauth_scope: SCOPE, conversation: @owner.agents.sole.conversation,
        oauth_client: { "client_id" => "synthetic-client-id", "client_secret" => "synthetic-client-secret", "token_endpoint_auth_method" => "client_secret_post" },
        oauth_tokens: OLD, oauth_state: ("ordinary-state" if name == "first_gmail"), oauth_pending: { "ordinary" => true })
    end

    def outside_browser = open_session.tap { it.host! "localhost" }

    def directives(response)
      response.headers["Content-Security-Policy"].to_s.split(";").map(&:split).to_h { [ it.first, it.drop(1).sort ] }
    end

    def issue(connector = @connector)
      post "/connectors/#{connector.id}/google_account_start", params: { expected_email: EXPECTED }
      assert_response :created
      assert_equal "no-store", response.headers["Cache-Control"]
      link = URI(css_select("#google-account-start-link").sole["value"])
      assert_equal START, link.path
      assert_nil link.query
      link.fragment
    end

    def start(token)
      @visitor.post START, params: { start_token: token }, headers: FETCH
      assert_equal 303, @visitor.response.status
      URI(@visitor.response.location)
    end

    def callback(state, code: CODE, **extra)
      @visitor.get CALLBACK, params: { state: state, code: code, iss: "https://accounts.google.com", **extra }
    end

    def exchange_stub(query, code: CODE, scope: SCOPE)
      stub_request(:post, TOKEN).with { |request|
        body = URI.decode_www_form(request.body).to_h
        body["grant_type"] == "authorization_code" && body["code"] == code &&
          body["client_id"] == query.fetch("client_id") && body["client_secret"] == "synthetic-client-secret" &&
          body["redirect_uri"] == query.fetch("redirect_uri") && challenge(body["code_verifier"]) == query.fetch("code_challenge")
      }.to_return(body: { access_token: ACCESS, refresh_token: REFRESH, expires_in: 3600, token_type: "Bearer", scope: scope }.to_json)
    end

    def challenge(verifier) = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier.to_s), padding: false)

    def profile_stub(email)
      stub_request(:get, PROFILE).with(headers: { "Authorization" => "Bearer #{ACCESS}" }).to_return(body: { emailAddress: email }.to_json)
    end
end
