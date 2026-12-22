require "test_helper"
require_relative "../test_helpers/fake_ajent"

# Sign-in through the real OmniAuth strategy against a fake provider: discovery,
# PKCE, nonce, the signed ID token and user info all run. Nothing here uses
# OmniAuth's test mode, so a mistake in the strategy's settings fails here.
class AjentSignInTest < ActionDispatch::IntegrationTest
  include FakeAjentTestHelper

  setup do
    @test_mode = OmniAuth.config.test_mode
    OmniAuth.config.test_mode = false
    @ajent = FakeAjent.new
  end
  teardown { OmniAuth.config.test_mode = @test_mode }

  test "an admitted person with a verified email signs in and meets the starter agent, keyed by sub" do
    sign_in_through @ajent
    assert_redirected_to edit_username_path
    claim_username

    user = User.find_by!(oidc_sub: "sub-maya") # tenancy-ok: test reads the person it signed in
    assert_equal "operator@example.com", user.email
    assert_equal "Assistant", user.agents.sole.name
    assert_select "h1", "Your office"
    assert_select ".home-card h2", "Assistant"
  end

  test "the session cookie is httponly, lax, and expires" do
    sign_in_through @ajent

    cookie = Array(response.headers["Set-Cookie"]).flat_map(&:lines).grep(/_durable_assistants_session/).first.downcase
    assert_includes cookie, "httponly"
    assert_includes cookie, "samesite=lax"
    assert_match(/expires=/, cookie)
    assert_equal 30.days, Rails.application.config.session_options[:expire_after]
    assert_equal Rails.env.production?, Rails.application.config.session_options[:secure]
  end

  test "signing out ends the session here and sends the browser to the provider's end_session_endpoint, to end its session too" do
    sign_in_through @ajent
    delete sign_out_path

    assert_response :see_other
    logout = URI(response.location)
    assert_equal "https://www.example.com/oauth/logout", "#{logout.scheme}://#{logout.host}#{logout.path}"
    params = Rack::Utils.parse_query(logout.query)
    assert_equal %w[ id_token_hint post_logout_redirect_uri ], params.keys.sort
    assert_equal root_url, params["post_logout_redirect_uri"]
    hint = JSON::JWT.decode(params["id_token_hint"], :skip_verification)
    assert_equal [ Rails.application.config.x.oidc.issuer, Rails.application.config.x.oidc.client_id ], hint.values_at(:iss, :aud)

    get root_path
    assert_redirected_to sign_in_path
  end

  # A session kept from before sign-in stored the ID token, or one started without it, still ends the provider's:
  # this app's client names who is asking, which the provider checks against its registered return address.
  test "a session without an ID token signs out at the provider by naming this app's client" do
    stub_request(:any, FakeAjent::URLS).to_rack(@ajent)
    sign_in_via_ajent
    assert_nil session[:id_token]
    delete sign_out_path

    assert_response :see_other
    logout = URI(response.location)
    assert_equal "https://www.example.com/oauth/logout", "#{logout.scheme}://#{logout.host}#{logout.path}"
    assert_equal({ "client_id" => Rails.application.config.x.oidc.client_id, "post_logout_redirect_uri" => root_url },
      Rack::Utils.parse_query(logout.query))

    get root_path
    assert_redirected_to sign_in_path
  end

  test "a sign-out address with its own query keeps it, beside what this app adds" do
    stub_request(:any, FakeAjent::URLS).to_rack(@ajent)
    stub_ajent_discovery(end_session_endpoint: "#{Rails.application.config.x.oidc.issuer}/oauth/logout?tenant=household")
    sign_in_via_ajent
    delete sign_out_path

    assert_equal({ "tenant" => "household", "client_id" => Rails.application.config.x.oidc.client_id, "post_logout_redirect_uri" => root_url },
      Rack::Utils.parse_query(URI(response.location).query))
  end

  test "a provider with no sign-out address, or none set up here, ends only the session here, and nothing is reported" do
    stub_request(:any, FakeAjent::URLS).to_rack(@ajent)
    stub_ajent_discovery(end_session_endpoint: nil)
    sign_in_via_ajent
    assert_no_error_reported { delete sign_out_path }
    assert_redirected_to sign_in_path

    stub_ajent_discovery(end_session_endpoint: "#{Rails.application.config.x.oidc.issuer}/oauth/logout")
    sign_in_via_ajent
    config = Rails.application.config.x.oidc
    secret, config.client_secret = config.client_secret, nil
    WebMock::RequestRegistry.instance.reset!
    begin
      delete sign_out_path
    ensure
      config.client_secret = secret
    end
    assert_redirected_to sign_in_path
    assert_not_requested :get, %r{/\.well-known/openid-configuration\z}
  end

  test "when the provider cannot be reached at sign-out, only the session here ends" do
    sign_in_through @ajent
    id_token = session[:id_token]
    assert id_token.present?, "signing in keeps the id token, so its absence from the report below is checked"
    stub_request(:get, %r{/\.well-known/openid-configuration\z}).to_timeout
    report = assert_error_reported(RuntimeError) { delete sign_out_path }

    assert report.handled
    assert_includes report.error.message, "OIDC sign-out discovery failed"
    assert_not_includes report.inspect, id_token
    assert_redirected_to sign_in_path
    get root_path
    assert_redirected_to sign_in_path
  end

  test "a page asked for while signed out, with its query, is where sign-in comes back to" do
    get connectors_path(gallery: "clio", q: "a b")
    assert_redirected_to sign_in_path

    sign_in_through @ajent
    assert_redirected_to edit_username_path
    patch username_path, params: { user: { username: "maya" } }
    assert_redirected_to "/connectors?gallery=clio&q=a+b"
  end

  test "an email the provider has not verified signs nobody in" do
    sign_in_through FakeAjent.new(email_verified: false)
    assert_redirected_to sign_in_path
    follow_redirect!
    assert_select ".flash", "Confirm your email first. We sent you a link."
    assert_select "a[href=?]", "#{Rails.application.config.x.oidc.issuer}/users/confirmation/new", text: "Send it again"

    assert_equal 0, User.count # tenancy-ok: proving nobody was created
  end

  test "a verified stranger signs in when open sign-up is on" do
    sign_in_through FakeAjent.new(email: "stranger@example.com")
    assert_redirected_to edit_username_path

    get root_path
    assert_response :success
  end

  test "a stranger open sign-up admits starts in a self-serve workspace of their own, with the starter" do
    sign_in_through FakeAjent.new(sub: "sub-stranger", email: "stranger@example.com")
    assert_redirected_to edit_username_path

    stranger = User.find_by!(oidc_sub: "sub-stranger") # tenancy-ok: test reads the person it signed in
    assert stranger.personal_workspace.self_serve?
    assert_equal [ stranger.personal_workspace ], stranger.workspaces.to_a
    assert_equal "Assistant", stranger.agents.sole.name
  end

  test "every stranger open sign-up admits gets a starter of their own; each listed person starts with their own" do
    sign_in_through FakeAjent.new(sub: "sub-first", email: "first@example.com")
    sign_in_through FakeAjent.new(sub: "sub-second", email: "second@example.com")
    sign_in_through FakeAjent.new(sub: "sub-maya", email: "member@example.com")

    first, second, listed = %w[ sub-first sub-second sub-maya ].map { User.find_by!(oidc_sub: it) } # tenancy-ok: test reads the people it signed in
    assert_equal "Assistant", first.agents.sole.name
    assert_equal "Assistant", second.agents.sole.name
    assert_not_equal first.agents.sole.email_name, second.agents.sole.email_name
    assert second.agents.sole.workspace.self_serve?
    assert_equal 1, listed.agents.count, "each person the install lists gets their own starter"
  end

  test "an unverified stranger cannot sign in even when open sign-up is on" do
    sign_in_through FakeAjent.new(email: "stranger@example.com", email_verified: false)
    assert_redirected_to sign_in_path
    assert_equal 0, User.count # tenancy-ok: proving nobody was created
  end

  test "a person who says no at the provider, or a forged state, is told sign-in did not complete" do
    stub_request(:any, FakeAjent::URLS).to_rack(@ajent)
    post ajent_auth_path
    get @ajent.deny(response.location)
    follow_redirect! while response.redirect?
    assert_select ".flash", "Sign-in did not complete."

    post ajent_auth_path
    callback = @ajent.approve(response.location)
    get callback.sub(/state=[^&]+/, "state=forged")
    follow_redirect! while response.redirect?
    assert_select ".flash", "Sign-in did not complete."
    assert_equal 0, User.count # tenancy-ok: proving nobody was created
  end

  test "a nonce in the callback's address cannot stand in for the one this browser's sign-in kept" do
    stub_request(:any, FakeAjent::URLS).to_rack(@ajent)
    @ajent.token_nonce = "nonce-of-another-sign-in"
    post ajent_auth_path
    callback = @ajent.approve(response.location)

    get "#{callback}&nonce=nonce-of-another-sign-in"
    follow_redirect! while response.redirect?

    assert_select ".flash", "Sign-in did not complete."
    get root_path
    assert_redirected_to sign_in_path
    assert_equal 0, User.count # tenancy-ok: proving nobody was created
  end

  test "a provider that cannot be reached admits nobody, and says so" do
    [ :to_timeout, [ :to_return, { status: 503 } ], [ :to_raise, SocketError ] ].each do |outage|
      stub = stub_request(:any, FakeAjent::URLS)
      outage.is_a?(Array) ? stub.public_send(outage.first, outage.last) : stub.public_send(outage)

      post ajent_auth_path
      follow_redirect!
      assert_response :service_unavailable, outage.inspect
      assert_select "h1", "SSO isn’t reachable"

      get root_path
      assert_redirected_to sign_in_path
    end
    assert_equal 0, User.count # tenancy-ok: proving nobody was created
  end

  test "a provider that goes down between the two halves of sign-in admits nobody" do
    stub_request(:any, FakeAjent::URLS).to_rack(@ajent)
    post ajent_auth_path
    callback = @ajent.approve(response.location)
    stub_request(:post, "https://www.example.com/oidc/token").to_return(status: 502)

    get callback
    follow_redirect!

    assert_response :service_unavailable
    assert_select "h1", "SSO isn’t reachable"
    get root_path
    assert_redirected_to sign_in_path
  end

  test "people already signed in keep working while the provider is down: no call to it per request" do
    sign_in_through @ajent
    stub_request(:any, FakeAjent::URLS).to_timeout
    WebMock.reset_executed_requests!

    get root_path
    assert_response :success
    assert_not_requested :any, FakeAjent::URLS
  end

  test "the sign-in button names the install's provider, or SSO where it names none" do
    get sign_in_path
    assert_select "button", "Continue with SSO"

    with_setting(:oidc, :name, "Acorn") { get sign_in_path }
    assert_select "button", "Continue with Acorn"
  end

  # The sign-in page sends a session onwards to the agents, and the agents
  # send someone who isn't there back to sign in: a session naming a person
  # who is gone went round between the two until the browser gave up (#61).
  test "a session whose person is gone is ended, and the sign-in page shows" do
    sign_in_through @ajent
    follow_redirect! while response.redirect?
    User.find_by!(oidc_sub: "sub-maya").destroy! # tenancy-ok: the test removes the person it signed in

    get root_path
    assert_redirected_to sign_in_path
    follow_redirect!
    assert_response :success
    assert_select "button", "Continue with SSO"
  end

  test "someone Access signed in is claimed by their provider sub, and nothing they made is lost" do
    User.create!(oidc_sub: "cloudflare-access:operator@example.com", email: "operator@example.com") # an ordinary workspace, as before sign-up was open
    access = User.sign_in!(sub: "cloudflare-access:operator@example.com", email: "operator@example.com", name: nil)
    agent = access.agents.sole
    agent.update!(instructions: "Edited, since")
    conversation = agent.conversation
    connector = access.mcp_servers.create!(name: "notes", url: "https://notes.example.com/mcp")

    sign_in_through @ajent
    follow_redirect! while response.redirect?
    assert_response :success

    assert_equal 1, User.count # tenancy-ok: proving nobody was duplicated
    claimed = User.find_by!(oidc_sub: "sub-maya") # tenancy-ok: test reads the person it signed in
    assert_equal access.id, claimed.id
    assert_equal [ agent.id ], claimed.agents.ids
    assert_equal "Edited, since", claimed.agents.sole.reload.instructions
    assert_equal [ conversation.id ], claimed.conversations.ids
    assert_equal [ connector.id ], claimed.mcp_servers.ids

    delete sign_out_path
    sign_in_through @ajent
    assert_equal 1, User.count, "signing in again finds the same person by sub" # tenancy-ok: proving nobody was duplicated
  end

  test "a provider subject that already has a row wins, and the Access row is left alone" do
    User.create!(oidc_sub: "cloudflare-access:operator@example.com", email: "operator@example.com") # an ordinary workspace, as before sign-up was open
    access = User.sign_in!(sub: "cloudflare-access:operator@example.com", email: "operator@example.com", name: nil)
    existing = User.sign_in!(sub: "sub-maya", email: "someone-else@example.com", name: nil)

    sign_in_through @ajent

    assert_equal "sub-maya", existing.reload.oidc_sub
    assert_equal "operator@example.com", existing.email
    assert_equal "cloudflare-access:operator@example.com", access.reload.oidc_sub
    assert_equal 2, User.count # tenancy-ok: proving nothing was merged or deleted
  end

  test "an email alone claims nothing: only the row Access made for it" do
    other = User.sign_in!(sub: "another-provider-sub", email: "operator@example.com", name: nil)

    sign_in_through @ajent

    assert_equal "another-provider-sub", other.reload.oidc_sub
    assert_equal 2, User.count # tenancy-ok: proving nobody was claimed by email alone
  end

  test "the front door has one bright way in" do
    get sign_in_path
    assert_select "section.sign-in--door button.sign-in__door", "Continue with SSO"
  end

  test "the sign-in page names the provider from settings, and offers no way in where none is set up" do
    get sign_in_path
    assert_select "button", "Continue with SSO"

    with_setting(:oidc, :name, "Acme ID") do
      get sign_in_path
      assert_select "button", "Continue with Acme ID"
      assert_select "p", /Acme ID account/
    end

    with_setting(:oidc, :client_id, nil) do
      get sign_in_path
      assert_select "button", false
      assert_select "p", /not set up here/
    end
  end

  test "sign-in failures report to Rails.error with strategy and error type without tokens or params, except access_denied" do
    reported = []
    subscriber = Struct.new(:events) do
      def report(error, handled:, severity:, context:, source: nil)
        events << { error: error, handled: handled, severity: severity, context: context }
      end
    end.new(reported)
    Rails.error.subscribe(subscriber)

    stub_request(:any, FakeAjent::URLS).to_rack(@ajent)

    post ajent_auth_path
    get @ajent.deny(response.location)
    assert_empty reported, "person cancelling at the provider must not report"

    post ajent_auth_path
    callback = @ajent.approve(response.location)
    get callback.sub(/state=[^&]+/, "state=forged")
    assert_equal 1, reported.size
    entry = reported.sole
    assert_equal true, entry[:handled]
    assert_equal({ strategy: "ajent", error_type: "csrf_detected" }, entry[:context].except(:rails))

    reported.clear
    OmniAuth.config.on_failure.call(
      "omniauth.error" => RuntimeError.new("access_denied"),
      "omniauth.error.type" => :invalid_credentials,
      "omniauth.error.strategy" => Struct.new(:name).new(:ajent),
      "QUERY_STRING" => "code=secret-code&state=secret-state"
    )
    assert_equal 1, reported.size
    entry = reported.sole
    assert_equal true, entry[:handled]
    assert_equal({ strategy: "ajent", error_type: "invalid_credentials" }, entry[:context].except(:rails))

    reported.clear
    post ajent_auth_path
    token_callback = @ajent.approve(response.location)
    stub_request(:post, "https://www.example.com/oidc/token").to_return(status: 502)
    get token_callback
    assert_equal 1, reported.size
    entry = reported.sole
    assert_equal true, entry[:handled]
    assert_equal({ strategy: "ajent", error_type: "unreachable" }, entry[:context].except(:rails))
  ensure
    Rails.error.unsubscribe(subscriber) if subscriber
  end
end
