require "test_helper"
require_relative "../test_helpers/fake_oauth_mcp"

class SlackInstanceAppTest < ActionDispatch::IntegrationTest
  T, BAD, ID, SEC = "https://slack.com/api/oauth.v2.user.access", "https://evil.test/t", "99.42", "syn-sec"
  UNSET = /instance's slack app, which isn't configured/

  setup do
    sign_in_via_ajent
    @u = User.find_by!(oidc_sub: "42") # tenancy-ok: test
    @f = FakeOauthMcp.new(token_endpoint: T).tap { it.know_client(ID) }
  end

  test "connects and renews" do
    Rails.logger.broadcast_to(l = Logger.new(log = StringIO.new))
    k, r = %w[ client_id client_secret ], @f.token_requests
    @u.personal_workspace.update!(passbolt_url: "https://198.51.100.1", passbolt_private_key: "k", passbolt_passphrase: "p")
    get connectors_path
    assert_select "#gallery_slack [name='connector[vault_entry]'][required]"
    a = with_app do
      assert_raises(WebMock::NetConnectNotAllowedError) { mk("u").sign_in_url }
      stub!
      get connectors_path
      assert_select "#gallery_slack_web [name='connector[client_id]']:not([required])"
      assert_select "#gallery_slack_web [name='connector[vault_entry]']", 0
      assert !response.body.include?(SEC)
      x, b = go("s"), go("a")
      assert [ x, b ].all? { it.signed_in? && it.on_instance_app? } && !x.vault_app? && x.rotating_refresh? && x.oauth_tokens["access_token"] != b.oauth_tokens["access_token"]
      assert_equal [ [ ID, SEC ] ] * 2, r.map { it.values_at(*k) }
      clean(x, log)
      exp(x)
      assert_equal "echo: hi", x.call_tool("echo", { text: "hi" })["content"][0]["text"]
      assert_equal [ "refresh_token", ID, SEC ], r.sole.values_at("grant_type", *k)
      clean(x, log)
      x
    end
    exp(a)
    assert_match UNSET, assert_raises(McpServer::Unreachable) { a.call_tool("echo", {}) }.message
    post connector_sign_in_path(a)
    deny(a)
    assert (r + @f.registrations).empty? && a.reload.signed_in?
  ensure
    Rails.logger.stop_broadcasting_to(l) if l
  end

  test "pins and overrides" do
    stub!
    add("s")
    assert_empty @u.mcp_servers
    assert_not_requested :any, /mcp\.slack\.com/
    @f.know_client("o")
    with_app do
      assert !McpServer.new(user: @u, name: "e", url: BAD, oauth_app: "slack").valid?
      @f.token_endpoint = BAD
      b = go("b")
      assert_not_requested :any, BAD
      assert @f.token_requests.empty? && !b.signed_in? && flash[:alert].include?("evil.test, not slack.com")
      v, p = mk("v", vault_entry: "S"), mk("p", client_id: "o", client_secret: "s")
      assert v.vault_app? && !v.on_instance_app? && !p.vault_app? && !p.on_instance_app? && q(p.sign_in_url)["client_id"] == "o"
      w, s = @u.personal_workspace, Tool::LinkToConnect
      assert s.services(w).include?("slack_web") && w.update_column(:self_serve, true) && s.services(w).grep(/slack/) == [ "slack_web" ]
    end
  end

  test "with no instance app, a Slack connector without a vault entry or a pasted app is refused when saved" do
    assert_not McpServer.instance_app?(:slack)
    bare = @u.mcp_servers.new(name: "bare", **McpServer.gallery_attributes(:slack))
    assert_not bare.valid?
    assert_equal [ "Vault entry can’t be blank: this install has no Slack app of its own" ], bare.errors.full_messages
    assert_no_difference -> { @u.mcp_servers.count } do
      post connectors_path, params: { connector: { gallery: "slack", name: "crafted" } }
    end
    assert mk("v", vault_entry: "S").persisted?
    assert mk("p", client_id: "o", client_secret: "s").persisted?
    with_app { assert mk("i").persisted? }
  end

  test "with the instance's Slack app, only the new Slack is offered, to a person or by an agent's link; without it, both entries are" do
    services = -> { Tool::LinkToConnect.services(Workspace.find(@u.personal_workspace.id)) }
    get connectors_path
    assert_select "#gallery_slack", 1
    assert_select "#gallery_slack_web", 1
    with_app do
      get connectors_path
      assert_select "#gallery_slack", 0
      assert_select "#gallery_slack_web", 1
      assert_equal [ "slack_web" ], services.call.grep(/slack/)
    end
  end

  test "a connection made with the old Slack stays, signed in and on its own page, where the old one is no longer offered" do
    stub!
    old = mk("slack", client_id: "o", client_secret: "s", oauth_tokens: { "access_token" => "old-token" })
    with_app do
      get connectors_path
      assert_select "a[href=?]", connector_path(old)
      get connector_path(old)
      assert_response :success
      assert_select "form[action=?]", connector_sign_in_path(old)
    end
  end

  test "client_information guards" do
    no_id = @u.mcp_servers.create!(name: "no_id", url: "https://mcp.example.test/mcp", oauth_client: { "issuer" => "https://mcp.example.test" })
    assert_nil McpServer::Authorization.new(no_id).client_information
    with_app do
      m = mk("m", oauth_client: { "issuer" => "https://slack.com", "client_secret" => "evil", "token_endpoint_auth_method" => "none" })
      assert_equal({ "client_id" => ID, "client_secret" => SEC, "token_endpoint_auth_method" => "client_secret_post", "issuer" => "https://slack.com" },
        McpServer::Authorization.new(m).client_information)
    end
  end

  private
    def add(n) = post(connectors_path, params: { connector: { gallery: "slack", name: n } })
    def mk(n, **a) = @u.mcp_servers.create!(name: n, **McpServer.gallery_attributes(:slack), **a)
    def stub! = stub_request(:any, %r{\Ahttps://(mcp\.slack\.com|slack\.com|evil\.test)/}).to_rack(@f)
    def q(u) = Rack::Utils.parse_query(URI(u).query)
    def exp(c) = @f.token_requests.clear && c.update!(oauth_tokens: c.oauth_tokens.merge("expires_at" => 0))
    def clean(c, l) = assert(c.reload.oauth_client.to_h.except("issuer").empty? && [ ID, SEC ].none? { (c.attributes.to_json + l.string).include?(it) })
    def deny(c) = assert_redirected_to(connector_path(c)) && assert(flash[:alert]&.match?(UNSET) && @f.registrations.empty?)

    def go(n)
      add(n)
      assert_equal ID, q(loc = response.location)["client_id"]
      get connectors_callback_path(q(Rack::MockRequest.new(@f).get(loc).location))
      @u.mcp_servers.find_by!(name: n)
    end

    def with_app
      x = Rails.application.config.x
      s, x.connectors = x.connectors, x.connectors.to_h.deep_merge(apps: { slack: { client_id: ID, client_secret: SEC } })
      yield
    ensure
      x.connectors = s
    end
end
