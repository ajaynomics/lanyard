require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/mcp_test_helper"
require_relative "../test_helpers/fake_oauth_mcp"

class ConnectorsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include McpTestHelper
  include ActiveJob::TestHelper

  OAUTH_URL = "https://oauth.example.test/mcp".freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @agent = @user.agents.sole
    @conversation = create_conversation(@agent)
    @fake = FakeOauthMcp.new
    stub_request(:any, %r{\Ahttps://oauth\.example\.test/}).to_rack(@fake)
  end
  teardown { remove_sidecar_settings }

  test "an IMAP mailbox is added from the gallery with its server, username and password, and lists its tools away from the request" do
    get connectors_path
    assert_select "#gallery_imap input[name='connector[host]']"
    assert_select "#gallery_imap input[name='connector[token]'][type=password]"

    assert_enqueued_jobs 1, only: McpServerRefreshJob do
      post connectors_path, params: { connector: { gallery: "imap", name: "mail", host: "imap.example.com", port: "993", username: "maya@example.com",
        token: "app-password-1", url: "https://elsewhere.example.com/mcp" } }
    end
    connector = @user.mcp_servers.global.sole
    assert_redirected_to connector_path(connector)
    assert_equal [ "imaps://maya%40example.com@imap.example.com:993", "app-password-1" ], [ connector.url, connector.token ]
    assert connector.imap?
  end

  test "an X account is added from the gallery with its four values, which neither its page nor the log shows" do
    keys = { consumer_key: "ck-4417", consumer_secret: "cs-9902", access_token: "at-3318", access_secret: "as-6620" }
    get connectors_path
    keys.each_key { assert_select "#gallery_x input[name='connector[#{it}]'][type=password]" }

    log = StringIO.new
    Rails.logger.broadcast_to(capture = ActiveSupport::Logger.new(log))
    post connectors_path, params: { connector: { gallery: "x", name: "x", url: "https://elsewhere.example.com/mcp", **keys } }
    connector = @user.mcp_servers.global.sole
    assert_redirected_to connector_path(connector)
    assert_equal [ McpServer::X::URL, keys.stringify_keys ], [ connector.url, JSON.parse(connector.token) ]

    perform_enqueued_jobs
    get connector_path(connector)
    assert_select "li", text: /create_post/
    assert_no_match Regexp.union(keys.values), response.body
    assert_match 'consumer_key" => "[FILTERED]"', log.string, "the request was logged, with the values filtered"
    assert_no_match Regexp.union(keys.values), log.string
  ensure
    Rails.logger.stop_broadcasting_to(capture) if capture
  end

  test "a connector with a token is added for all conversations and its tools are listed away from the request" do
    assert_enqueued_jobs 1, only: McpServerRefreshJob do
      post connectors_path, params: { connector: { name: "wiki", url: MCP_URL, token: "secret-token-1" } }
    end
    connector = @user.mcp_servers.global.sole
    assert_redirected_to connector_path(connector)
    assert_equal "secret-token-1", connector.token
    get connectors_path
    assert_select "#connectors .ui-status", "Listing tools…"
    get connector_path(connector)
    assert_select ".ui-skeleton[aria-label=?]", "Listing its tools"

    stub_mcp_server(tools: [ mcp_tool("search", description: "Searches the wiki.") ])
    perform_enqueued_jobs
    get connector_path(connector)
    assert_select ".ui-group", /Asks you first.*search.*Searches the wiki/m
    assert_select "body", text: /secret-token-1/, count: 0
    assert_select ".ui-skeleton", count: 0
  end

  test "adding a connector that asks for sign-in goes to the service, and its callback signs in" do
    post connectors_path, params: { connector: { name: "fake", url: OAUTH_URL, conversation_id: @conversation.id } }

    assert_response :redirect
    assert response.location.start_with?("https://oauth.example.test/authorize?")
    connector = @conversation.mcp_servers.sole
    approved = Rack::MockRequest.new(@fake).get(response.location).location
    assert approved.start_with?("http://localhost/connectors/callback?")

    assert_enqueued_with(job: McpServerRefreshJob, args: [ connector ]) { get URI(approved).request_uri }
    assert_redirected_to conversation_connectors_path(@conversation)
    assert connector.reload.signed_in?
    perform_enqueued_jobs
    get conversation_connectors_path(@conversation)
    assert_select "#connectors", /Signed in.*Sign out/m
    assert_select "#connectors .list__item", /echo/
    assert_select "#connectors .ui-status", "Connected"
  end

  test "a sign-in started from a thread's Connect comes back to that thread once the service lets the person in, saying so" do
    post connectors_path, params: { connector: { name: "gmail", url: OAUTH_URL }, return_to_conversation_id: @conversation.id }
    connector = @user.mcp_servers.global.sole
    approved = Rack::MockRequest.new(@fake).get(response.location).location

    assert_enqueued_with(job: McpServerRefreshJob, args: [ connector ]) { get URI(approved).request_uri }
    assert_redirected_to conversation_path(@conversation)
    assert connector.reload.signed_in?

    stub_request(:get, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}").with(query: hash_including({})).to_return(body: { status: "idle" }.to_json)
    follow_redirect!
    assert_select "#flash .flash[role=status] .flash__message", "Signed in to Gmail. Getting it ready…"

    delete connector_sign_in_path(connector)
    post connector_sign_in_path(connector)
    get URI(Rack::MockRequest.new(@fake).get(response.location).location).request_uri
    assert_redirected_to connector_path(connector), "a later sign-in from its own page stays there"
    assert_equal "Signed in to gmail. Listing its tools…", flash[:notice]
  end

  test "a connector the thread's Connect doesn't name comes back to the thread signed in, unnamed" do
    post connectors_path, params: { connector: { name: "fake", url: OAUTH_URL }, return_to_conversation_id: @conversation.id }
    get URI(Rack::MockRequest.new(@fake).get(response.location).location).request_uri

    assert_redirected_to conversation_path(@conversation)
    assert_equal "Signed in. Getting it ready…", flash[:notice]
  end

  test "a Connect naming a thread in a workspace the person isn't in is not found, and adds nothing" do
    their_conversation = create_conversation(create_user(name: "Mallory").agents.sole, durable_id: "66")

    post connectors_path, params: { connector: { name: "fake", url: OAUTH_URL }, return_to_conversation_id: their_conversation.id }
    assert_response :not_found
    assert_empty @user.mcp_servers
  end

  test "a callback whose state matches no sign-in of this person's is refused" do
    post connectors_path, params: { connector: { name: "fake", url: OAUTH_URL } }
    approved = URI(Rack::MockRequest.new(@fake).get(response.location).location)
    query = Rack::Utils.parse_query(approved.query)

    get connectors_callback_path(code: query["code"], state: "forged")
    assert_redirected_to connectors_path
    assert_match(/doesn’t match one you started/, flash[:alert])

    get connectors_callback_path(code: query["code"])
    assert_match(/doesn’t match one you started/, flash[:alert])
    assert_not @user.mcp_servers.sole.signed_in?
  end

  # Google advertises RFC 9207's `iss`, and its Cancel comes back with
  # error=access_denied and no `iss`: said plainly, not as the `iss` refusal.
  test "a person who cancels at the service's sign-in is told so, nothing is connected, and Sign in is still there" do
    @fake.iss_supported = true
    post connectors_path, params: { connector: { name: "fake", url: OAUTH_URL } }
    connector = @user.mcp_servers.sole
    state = Rack::Utils.parse_query(URI(response.location).query)["state"]

    get connectors_callback_path(error: "access_denied", state: state)
    assert_redirected_to connector_path(connector)
    assert_equal "You cancelled signing in to fake, so nothing was connected. You can connect it again here any time.", flash[:alert]
    assert_empty @fake.token_requests
    assert_not connector.reload.signed_in?
    follow_redirect!
    assert_select ".settings__problem button", "Sign in"
  end

  # A Google Workspace that blocks apps its admin hasn't approved sends the person back
  # with admin_policy_enforced and no `iss`: a plain line, never the `iss` refusal or the provider's words.
  test "a sign-in the person's organisation blocks is told plainly, nothing is connected, and Sign in is still there" do
    @fake.iss_supported = true
    post connectors_path, params: { connector: { name: "fake", url: OAUTH_URL } }
    connector = @user.mcp_servers.sole
    state = Rack::Utils.parse_query(URI(response.location).query)["state"]

    with_setting(:app, :name, "Acorn") do
      get connectors_callback_path(error: "admin_policy_enforced", error_description: "synthetic provider message", state: state)
    end
    assert_redirected_to connector_path(connector)
    assert_equal "fake couldn’t connect because the sign-in was blocked. If your organization’s admin limits which services " \
      "can use your account, ask them to allow Acorn, or connect a different account.", flash[:alert]
    assert_no_match(/synthetic provider message|iss|admin_policy_enforced/, flash[:alert])
    assert_empty @fake.token_requests
    assert_not connector.reload.signed_in?
    follow_redirect!
    assert_select ".settings__problem button", "Sign in"
  end

  test "a blocked sign-in names the install by its own configured name" do
    @fake.iss_supported = true
    post connectors_path, params: { connector: { name: "fake", url: OAUTH_URL } }
    state = Rack::Utils.parse_query(URI(response.location).query)["state"]

    with_setting(:app, :name, "Example Helpers") do
      get connectors_callback_path(error: "admin_policy_enforced", state: state)
    end
    assert_match "ask them to allow Example Helpers, or connect a different account.", flash[:alert]
    assert_no_match(/Acorn/, flash[:alert])
  end

  test "where the service advertises `iss`, a callback with a code and no `iss` is still refused" do
    @fake.iss_supported = true
    post connectors_path, params: { connector: { name: "fake", url: OAUTH_URL } }
    query = Rack::Utils.parse_query(URI(Rack::MockRequest.new(@fake).get(response.location).location).query)

    get connectors_callback_path(code: query["code"], state: query["state"])
    assert_match(/carried no `iss`/, flash[:alert])
    assert_empty @fake.token_requests
    assert_not @user.mcp_servers.sole.signed_in?
  end

  test "signing out forgets the tokens and offers sign-in again" do
    post connectors_path, params: { connector: { name: "fake", url: OAUTH_URL } }
    get URI(Rack::MockRequest.new(@fake).get(response.location).location).request_uri
    assert @user.mcp_servers.sole.signed_in?
    connector = @user.mcp_servers.sole

    delete connector_sign_in_path(connector)
    assert_not connector.reload.signed_in?
    get connectors_path
    assert_select "#connectors form[action='#{connector_sign_in_path(connector)}'] button", "Sign in again"
    assert_select "#connectors .ui-status[data-kind=attention]", "Needs sign-in"
    get connector_path(connector)
    assert_select ".settings__problem", /Signed out\..*Sign in again/m
  end

  test "a broken connector says why with its fix, and the conversation's header counts those it uses" do
    create_mcp_server(@agent, name: "wiki", tools: [ mcp_tool("search") ]).update!(refresh_error: "Could not reach wiki: 503.")
    create_mcp_server(@agent, name: "docs", tools: [ mcp_tool("read") ])
    create_mcp_server(@agent, name: "mail", url: OAUTH_URL, tools: [ mcp_tool("send") ]).update!(refresh_error: "mail needs you to sign in again.", sign_in_needed: true)

    get connectors_path
    assert_select "#connectors .ui-row", /wiki.*Could not reach wiki: 503\..*Error.*Retry/m
    assert_select "#connectors .ui-row", /docs.*1 tool.*Connected/m
    assert_select "#connectors .ui-row", /mail.*needs you to sign in again.*Needs sign-in.*Sign in again/m

    stub_request(:get, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}").with(query: hash_including({})).to_return(body: { status: "idle" }.to_json)
    get conversation_path(@conversation)
    assert_select "#connectors_button", /Tools\s*· 2 need you/

    @user.mcp_servers.create!(name: "wiki", enabled: false, conversation: @conversation)
    get conversation_path(@conversation)
    assert_select "#connectors_button", /Tools\s*· 1 needs you/
  end

  test "a server that needs no sign-in just lists its tools" do
    stub_mcp_server(tools: [ mcp_tool("search") ])

    assert_enqueued_jobs 1, only: McpServerRefreshJob do
      post connectors_path, params: { connector: { name: "wiki", url: MCP_URL } }
    end
    assert_redirected_to connector_path(@user.mcp_servers.sole)
    assert_match(/needs no sign-in/, flash[:notice])
  end

  test "pi's mcp.json entries are accepted as pasted, with literal values" do
    json = { mcpServers: { docs: { url: MCP_URL, headers: { "Authorization" => "Bearer abc", "X-Team" => "one" } },
                           linear: { url: OAUTH_URL, oauth: { clientId: "my-app", clientSecret: "shh", scope: "read" } } } }.to_json
    post connectors_path, params: { connector: { json: json, conversation_id: @conversation.id } }

    docs, linear = @conversation.mcp_servers.to_a
    assert_equal({ "Authorization" => "Bearer abc", "X-Team" => "one" }, docs.request_headers)
    assert docs.authorized_by_header?
    assert_equal [ "my-app", "read" ], [ linear.oauth_client["client_id"], linear.oauth_scope ]
    assert_not_includes linear.ciphertext_for(:oauth_client), "shh"

    {
      { files: { command: "npx", env: { "TOKEN" => "${TOKEN}" } } } => "files: uses ${…} or !command; paste the value itself.",
      { gh: { url: MCP_URL, headers: { "Authorization" => "Bearer ${GITHUB_TOKEN}" } } } => "gh: uses ${…} or !command; paste the value itself.",
      { gh: { url: MCP_URL, oauth: { clientSecret: "!pass show gh" } } } => "gh: uses ${…} or !command; paste the value itself.",
      { old: { url: MCP_URL, type: "sse" } } => "old: uses sse; only http or streamable-http works with a url.",
      [ 1 ] => /Paste an object of servers/
    }.each do |entry, message|
      post connectors_path, params: { connector: { json: entry.to_json } }
      assert_match message.is_a?(Regexp) ? message : /\A#{Regexp.escape(message)}\z/, flash[:alert]
    end
    assert_equal 2, @user.mcp_servers.count
  end

  test "a conversation's entry with no address switches one of the person's connectors off for that conversation only" do
    create_mcp_server(@agent, name: "wiki", tools: [ mcp_tool("search") ])
    other = create_conversation(@agent, durable_id: "13")

    post connectors_path, params: { connector: { json: { wiki: { enabled: false } }.to_json, conversation_id: @conversation.id } }
    assert_redirected_to conversation_connectors_path(@conversation)
    assert_nil @conversation.tool("mcp__wiki__search")
    assert other.tool("mcp__wiki__search")
    get conversation_connectors_path(@conversation)
    assert_select "#connectors", /Off for this agent/

    delete connector_path(@conversation.mcp_servers.sole)
    assert @conversation.reload.tool("mcp__wiki__search")
  end

  # The owner's proof of pi's hot reload: Rails sends the whole definition with
  # every message, so a connector added, or switched off, changes the next turn.
  test "a connector created or switched off changes the conversation's next message, globally and for one conversation" do
    sent, lookups = [], []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").with do
      definition = JSON.parse(it.body)["definition"]
      sent << definition["tools"].pluck("name")
      lookups << definition.fetch("lookup", []).pluck("name")
    end.to_return(status: 202, body: { id: 1 }.to_json)
    say = ->(text) { post conversation_submissions_path(@conversation), params: { content: text, request_id: SecureRandom.uuid } }
    looked_up = -> { [ sent.last.grep(/\Amcp__/), lookups.last.grep(/\Amcp__/) ] }
    say.("first run")
    assert_empty sent.last.grep(/\Amcp__/)

    post connectors_path, params: { connector: { name: "wiki", url: MCP_URL, token: "t" } }
    post connectors_path, params: { connector: { name: "notes", url: MCP_URL, token: "t", conversation_id: @conversation.id } }
    stub_mcp_server(tools: [ mcp_tool("search") ])
    perform_enqueued_jobs
    say.("with connectors")
    assert_equal [ %w[ mcp__notes__search ], %w[ mcp__wiki__search ] ], looked_up.(), "a new connector of the person's is looked up; the conversation's own is core"

    wiki = @user.mcp_servers.global.sole
    patch agent_core_connector_path(@agent, wiki), params: { on: "1" }
    follow_redirect!
    assert_select "#settings_saved", "Saved"
    assert_select "#core_mcp_server_#{wiki.id}[role=switch][checked]"
    say.("core for it")
    assert_equal %w[ mcp__notes__search mcp__wiki__search ], sent.last.grep(/\Amcp__/).sort

    patch connector_path(wiki), params: { connector: { loaded: false } }
    assert @agent.core?(wiki), "a person's connector has no one switch for every agent"
    patch agent_core_connector_path(@agent, wiki), params: { on: "0" }
    say.("found when needed")
    assert_equal [ %w[ mcp__notes__search ], %w[ mcp__wiki__search ] ], looked_up.()

    patch connector_path(wiki), params: { connector: { enabled: false } }
    patch connector_path(@conversation.mcp_servers.sole), params: { connector: { enabled: false } }
    say.("without them")
    assert_empty sent.last.grep(/\Amcp__/)
    assert_equal 5, sent.size
  end

  test "someone else's connectors and conversations are not found" do
    mallory = create_user(name: "Mallory").agents.sole
    theirs = create_mcp_server(mallory)
    their_conversation = create_conversation(mallory, durable_id: "66")

    post connectors_path, params: { connector: { name: "wiki", url: MCP_URL, token: "t", conversation_id: their_conversation.id } }
    assert_response :not_found
    get conversation_connectors_path(their_conversation)
    assert_response :not_found
    [ -> { delete connector_path(theirs) }, -> { patch connector_path(theirs), params: { connector: { enabled: false } } },
      -> { post connector_sign_in_path(theirs) }, -> { delete connector_sign_in_path(theirs) }, -> { post connector_refresh_path(theirs) } ].each do |request|
      request.call
      assert_response :not_found
    end
    assert theirs.reload.enabled?

    mine = @user.mcp_servers.create!(name: "files", command: "npx")
    post connector_refresh_path(mine), params: { conversation_id: their_conversation.id }
    assert_response :not_found
    post connectors_path(conversation_id: their_conversation.id), params: { connector: { json: { tools: { command: "npx" } }.to_json } }
    assert_response :not_found
    assert_no_enqueued_jobs only: McpServerRefreshJob
  end

  test "a pasted command connector for all conversations lists its tools on the computer of the conversation it was added from, with no sign-in" do
    @agent.create_computer!(provider: "local", state: "on")
    post connectors_path(conversation_id: @conversation.id), params: { connector: { json: { files: { command: "npx", args: [ "-y", "files-mcp" ] } }.to_json, conversation_id: "" } }
    connector = @user.mcp_servers.global.sole
    assert_redirected_to connector_path(connector)
    assert_enqueued_with(job: McpServerRefreshJob, args: [ connector, @conversation ])

    stub_command_connector(@conversation, name: "files", tools: [ mcp_tool("read") ])
    perform_enqueued_jobs
    get conversation_connectors_path(@conversation)
    assert_select "#connectors article", /files.*npx -y files-mcp.*Runs on the agent’s own computer, with the agent’s files and logins, once for each agent that uses it.*read/m

    get connector_path(connector)
    assert_select "form[action=?]", connector_refresh_path(connector), count: 0
    post connector_refresh_path(connector), params: { conversation_id: @conversation.id }
    assert_redirected_to conversation_connectors_path(@conversation)
    assert_enqueued_with(job: McpServerRefreshJob, args: [ connector, @conversation ])

    @agent.computer.update!(state: "off")
    get conversation_connectors_path(@conversation)
    assert_select "#connectors article .flash", /This agent has no computer switched on/
  end

  test "an empty command connector says it offers no tools only when it can run" do
    @user.mcp_servers.create!(name: "empty", command: "empty-mcp", refreshed_at: Time.current)
    computer = @agent.create_computer!(provider: "local", state: "on")

    get conversation_connectors_path(@conversation)
    assert_response :ok
    assert_select "#connectors article p", text: "It offers no tools."

    computer.update!(state: "off")
    get conversation_connectors_path(@conversation)
    assert_response :ok
    assert_select "#connectors article .flash", /This agent has no computer switched on/
    assert_select "#connectors article p", text: "It offers no tools.", count: 0
  end

  test "a Google gallery entry asks for a client ID only when the instance has no app, and takes its address from the gallery" do
    get connectors_path
    assert_select "#gallery_gmail input[name='connector[client_id]'][required]"
    assert_select "#gallery_gmail input[name='connector[url]']", count: 0

    x = Rails.application.config.x
    saved, x.connectors = x.connectors, x.connectors.to_h.deep_merge(apps: { google: { client_id: "instance-id", client_secret: "instance-secret" } })
    get connectors_path
    assert_select "#gallery_gmail input[name='connector[client_id]']:not([required])"
    assert_select "#gallery_gmail summary", /instead of this instance’s app/
    assert_select "#gallery_gmail", text: /instance-secret/, count: 0

    stub_request(:post, "https://gmailmcp.googleapis.com/mcp/v1").to_return(status: 503)
    post connectors_path, params: { connector: { name: "gmail", gallery: "gmail", url: MCP_URL } }
    gmail = @user.mcp_servers.find_by!(name: "gmail")
    assert_equal [ "https://gmailmcp.googleapis.com/mcp/v1", "google" ], [ gmail.url, gmail.oauth_app ]
    assert_equal McpServer.gallery_attributes(:gmail)[:oauth_scope], gmail.oauth_scope
  ensure
    x.connectors = saved if saved
  end

  test "a second account of a gallery service is added under its own name, and a name already taken is refused plainly" do
    stub_request(:post, "https://gmailmcp.googleapis.com/mcp/v1").to_return(status: 503)
    post connectors_path, params: { connector: { name: "gmail", gallery: "gmail", client_id: "my-google-app" } }
    get connectors_path
    assert_select "#gallery_gmail input[type=hidden][name='connector[name]']", count: 0
    assert_select "#gallery_gmail input[type=text][name='connector[name]'][value=gmail_2][pattern][required]"
    assert_select "#gallery_gmail .field__hint", /Short and lowercase/
    assert_select "#gallery_gmail button[aria-label=?]", "Add another Gmail", "Add another"
    get conversation_connectors_path(@conversation)
    assert_select "#gallery_gmail button[aria-label=?]", "Add another Gmail", "Add another", "an agent's own page knows about the person's"
    assert_select "#gallery_gmail input[type=text][name='connector[name]'][value=gmail_2]"
    assert_select "#gallery_notion button", "Connect"

    post connectors_path, params: { connector: { name: "gmail", gallery: "gmail", client_id: "my-google-app" } }
    assert_redirected_to workspace_connectors_path(@user.personal_workspace)
    assert_equal "gmail: Name is taken by another connector here; give this one its own", flash[:alert]
    assert_equal 1, @user.mcp_servers.count

    post connectors_path, params: { connector: { name: "gmail_work", gallery: "gmail", client_id: "my-google-app", url: MCP_URL } }
    work = @user.mcp_servers.find_by!(name: "gmail_work")
    assert_equal [ "https://gmailmcp.googleapis.com/mcp/v1", "https://www.googleapis.com/auth/gmail.modify" ],
      [ work.url, work.oauth_scope ], "the address and scope come from the gallery, never the form"
    get connectors_path
    listed = @user.mcp_servers.find_by!(name: "gmail").listing.size
    assert_select "#connectors .ui-row__label", { text: /\A\s*Gmail\s+#{listed} tools/ }, "the tools the app lists for it, as its page shows"
    assert_select "#connectors .ui-row__label", text: /\A\s*Gmail · gmail_work\s/
    assert_select "#connectors .ui-tile[data-initials=G]", 2
    get connector_path(work)
    assert_select "h1", "Gmail · gmail_work"
  end

  test "an unreachable connector on sign-in start reports without leaking tokens and redirects with an alert" do
    connector = @user.mcp_servers.create!(name: "fake_down", url: OAUTH_URL)
    stub_request(:any, %r{\Ahttps://oauth\.example\.test/}).to_timeout

    report = assert_error_reported(RuntimeError) { post connector_sign_in_path(connector) }

    assert report.handled
    assert_includes report.error.message, "McpServer::Unreachable"
    assert_equal connector.id, report.context[:mcp_server_id]
    assert_redirected_to connector_path(connector)
    assert_match(/Could not reach fake_down/, flash[:alert])
  end
end
