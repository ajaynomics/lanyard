require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Her link for Gmail, Calendar or Drive (Agent::GmailConnect), opened with no
# sign-in to the app, connects that service on her thread alone, as an in-app
# Connect would, and turned on: the gallery's own connector, not the
# third-party grant of Gmail search to one agent (GoogleAccountStart.bind_agent!).
class GoogleLinkConnectsThreadTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  CODE = "synthetic-google-code"
  ACCESS = "synthetic-new-access"
  TOKEN = "https://oauth2.googleapis.com/token"
  PROFILE = "https://gmail.googleapis.com/gmail/v1/users/me/profile"
  USER_INFO = "https://openidconnect.googleapis.com/v1/userinfo"
  EMAIL_SCOPE = "https://www.googleapis.com/auth/userinfo.email"
  SAME = { "Sec-Fetch-Site" => "same-origin" }.freeze

  setup do
    @apps = Rails.application.config.x.connectors[:apps]
    Rails.application.config.x.connectors[:apps] = { google: { client_id: "install-client", client_secret: "synthetic-install-secret" } }
    install_sidecar_settings
    @owner = create_user(name: "LinkOwner", email: "owner@example.com")
    @agent = @owner.agents.sole
    @agent.workspace.update!(self_serve: true)
    create_conversation(@agent)
    @other = @owner.start_agent("Other")
    @turns = stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions\z}).to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    host! "localhost"
  end

  teardown do
    Rails.application.config.x.connectors[:apps] = @apps
    remove_sidecar_settings
  end

  test "her Calendar link connects Calendar on her thread, turned on, and she is told" do
    connected = connect_by_link("calendar")

    assert_response :ok
    assert_includes response.body, "Connected. You can close this page."
    assert_equal @agent.conversation, connected.conversation
    assert connected.enabled?
    assert_equal ACCESS, connected.oauth_tokens["access_token"]
    assert_nil connected.gmail_grant
    perform_enqueued_jobs(only: McpServerRefreshJob)
    told = @agent.conversation.submissions.where("request_id LIKE ?", "connected:%").sole
    assert_match "Google Calendar is connected.", told.payload
    assert_nil @other.conversation.mcp_servers.find_by(name: "calendar"), "no other agent's thread has it"
  end

  test "her Drive link connects Drive outside self-serve" do
    @agent.workspace.update!(self_serve: false)
    connected = connect_by_link("drive")

    assert_response :ok
    assert connected.enabled?
    assert_equal McpServer.gallery_attributes(:drive)[:oauth_scope], connected.oauth_scope
  end

  test "in self-serve, her Drive link connects Drive on her thread too, for all of Drive" do
    connected = connect_by_link("drive")

    assert_response :ok
    assert connected.enabled?
    assert_equal McpServer.gallery_attributes(:drive)[:oauth_scope], connected.oauth_scope
  end

  test "her Gmail link connects the gallery's Gmail on her thread, turned on, with its tools, not a search-only grant" do
    connected = connect_by_link("gmail")
    in_app = @agent.conversation.mcp_servers.new(**McpServer.gallery_attributes(:gmail), user: @owner, name: "in_app", enabled: true)

    assert_response :ok
    assert connected.enabled?
    assert_nil connected.gmail_grant, "not bound to her as a third-party grant"
    assert_equal in_app.oauth_scope, connected.oauth_scope
    assert_equal in_app.send(:full_listing).pluck("name"), connected.send(:full_listing).pluck("name")
    assert_operator connected.send(:full_listing).size, :>, 1, "more than search"
    assert_not connected.gmail_granted_to?(@other.conversation)
  end

  test "her welcome email's Gmail link, signed before links named a service, connects Gmail the same way" do
    path = connect_google_link_path(Agent::GmailConnect.verifier.generate([ @agent.id, 3.days.from_now.to_i ], purpose: Agent::GmailConnect::PURPOSE))
    connected = connect_by_link("gmail", path:)

    assert_response :ok
    assert connected.enabled?
    assert_nil connected.gmail_grant
  end

  test "another Google account than her owner's connects nothing and turns nothing on" do
    connect_by_link("calendar", email: "someone-else@example.com")

    assert_response :unprocessable_content
    connector = @agent.conversation.mcp_servers.find_by!(name: "calendar")
    assert_not connector.enabled?
    assert_nil connector.oauth_tokens
    assert_not_requested @turns
  end

  test "once connected the link is spent, and a lapsed one starts nothing" do
    path = link_path("calendar")
    connect_by_link("calendar", path:)
    admitted { get path }
    assert_response :gone

    lapsed = link_path("gmail")
    travel(Tool::LinkToConnect::LASTS + 1.minute) do
      admitted { post lapsed, headers: SAME }
      assert_response :gone
    end
  end

  test "a start from the app, signed in, still saves the account turned off" do
    sign_in_via_ajent(subject: @owner.oidc_sub, email: @owner.email, name: @owner.name)
    connector = @agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(:calendar), user: @owner, name: "calendar", enabled: false)
    admitted do
      post "/connectors/#{connector.id}/google_account_start", params: { expected_email: @owner.email }
      token = URI(css_select("#google-account-start-link").sole["value"]).fragment
      post "/google_account_start", params: { start_token: token }, headers: SAME.merge("Origin" => "null")
      finish(URI(response.location), "calendar", @owner.email)
    end

    assert_response :ok
    assert_includes response.body, "still turned off"
    assert_not connector.reload.enabled?
    assert_equal ACCESS, connector.oauth_tokens["access_token"]
  end

  test "her link to connect Calendar is sent as this no-sign-in link, and any other service's as before" do
    assert_match %r{/connect/google/}, Tool::LinkToConnect.link(@agent, "calendar")
    assert_match %r{/connect/google/}, Tool::LinkToConnect.link(@agent, "gmail")
    assert_match %r{/connect/notion/}, Tool::LinkToConnect.link(@agent, "notion")
  end

  # Texted to a phone, it fits one SMS whole with words around it, as her other connect links do.
  test "on a short host her Google link is at most 70 characters, even for an agent numbered in the millions" do
    with_setting(:app, :url, "https://x.test") do
      assert_operator Tool::LinkToConnect.link(@agent, "calendar").length, :<=, 70
      large = Agent.new(id: 99_999_999, workspace: @agent.workspace, conversation: @agent.conversation)
      assert_operator Agent::GmailConnect.link_for(large, "calendar", lasts: Tool::LinkToConnect::LASTS).length, :<=, 70
    end
  end

  test "a link for one service opens no other" do
    token = URI(Tool::LinkToConnect.link(@agent, "calendar")).path.split("/").last
    assert_equal "calendar", Agent::GmailConnect.from_token(token).service
    assert_nil Agent::GmailConnect.from_token(token.sub(/.\z/) { it == "a" ? "b" : "a" })
  end

  {
    gmail: [ "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose", "archive_threads" ],
    drive: [ "https://www.googleapis.com/auth/drive.file", "edit_document" ]
  }.each do |service, (old_scope, write_tool)|
    test "once a thread #{service} covers it, an outgrown workspace #{service} stops showing reconnect and retires without deleting its grant" do
      @other.destroy!
      old_tokens = { "access_token" => "synthetic-old", "refresh_token" => "synthetic-old-refresh", "scope" => old_scope, "signed_in_at" => 1 }
      workspace_connector = @agent.workspace.mcp_servers.create!(**McpServer.gallery_attributes(service),
        user: @owner, name: service.to_s, oauth_scope: old_scope, oauth_tokens: old_tokens)
      assert workspace_connector.outgrown_scope?
      assert workspace_connector.resumable_by?(@owner)
      assert McpServer::Google.new(workspace_connector).reconnect_refusal(write_tool)

      connected = connect_by_link(service.to_s)
      assert_response :ok
      assert connected.enabled?
      assert_not connected.outgrown_scope?

      workspace_connector.reload
      assert_not workspace_connector.enabled?, "retired once covered"
      assert_equal old_tokens, workspace_connector.oauth_tokens, "the old grant is kept, not deleted"
      assert_not workspace_connector.outgrown_scope?
      assert_not workspace_connector.resumable_by?(@owner)
      assert_nil McpServer::Google.new(workspace_connector).reconnect_refusal(write_tool)
      assert_match "already connected", Tool::LinkToConnect.new(Invocation.new(conversation: @agent.conversation, arguments: { "service" => service.to_s })).refusal.to_s
      assert_not_includes (Conversation::Opening.new(@agent, person: @owner).connect_offer || {}).keys, :gmail if service == :gmail
    end
  end

  test "in a multi-agent workspace, an outgrown workspace Gmail stays on until every agent's thread covers it, then retires with its grant kept" do
    old_scope = "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose"
    old_tokens = { "access_token" => "synthetic-old", "refresh_token" => "synthetic-old-refresh", "scope" => old_scope, "signed_in_at" => 1 }
    workspace_gmail = @agent.workspace.mcp_servers.create!(**McpServer.gallery_attributes(:gmail),
      user: @owner, name: "gmail", oauth_scope: old_scope, oauth_tokens: old_tokens)

    connect_by_link("gmail")
    assert_response :ok
    assert workspace_gmail.reload.enabled?, "kept on while another agent still relies on it"
    assert_match "already connected", Tool::LinkToConnect.new(Invocation.new(conversation: @agent.conversation, arguments: { "service" => "gmail" })).refusal.to_s
    assert_nil Tool::LinkToConnect.new(Invocation.new(conversation: @other.conversation, arguments: { "service" => "gmail" })).refusal

    connect_by_link("gmail", path: URI(Tool::LinkToConnect.link(@other, "gmail")).path)
    assert_response :ok
    workspace_gmail.reload
    assert_not workspace_gmail.enabled?, "retired once every agent's thread covers it"
    assert_equal old_tokens, workspace_gmail.oauth_tokens, "grant preserved"
    assert_not workspace_gmail.outgrown_scope?
    assert_nil McpServer::Google.new(workspace_gmail).reconnect_refusal("archive_threads")
  end

  test "an outgrown thread connector is not cover for an outgrown workspace connector" do
    @other.destroy!
    old_scope = "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose"
    old_tokens = { "access_token" => "synthetic-old", "refresh_token" => "synthetic-old-refresh", "scope" => old_scope, "signed_in_at" => 1 }
    workspace_gmail = @agent.workspace.mcp_servers.create!(**McpServer.gallery_attributes(:gmail),
      user: @owner, name: "gmail", oauth_scope: old_scope, oauth_tokens: old_tokens)
    @agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(:gmail),
      user: @owner, name: "gmail", enabled: true, oauth_scope: old_scope, oauth_tokens: old_tokens)

    assert_not workspace_gmail.covered_by_thread?
    assert workspace_gmail.outgrown_scope?
    assert workspace_gmail.resumable_by?(@owner)
    assert McpServer::Google.new(workspace_gmail).reconnect_refusal("archive_threads")
  end

  test "a search-only gmail_grant on a thread is not cover for an outgrown workspace Gmail" do
    @other.destroy!
    old_scope = "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose"
    old_tokens = { "access_token" => "synthetic-old", "refresh_token" => "synthetic-old-refresh", "scope" => old_scope, "signed_in_at" => 1 }
    workspace_gmail = @agent.workspace.mcp_servers.create!(**McpServer.gallery_attributes(:gmail),
      user: @owner, name: "gmail", oauth_scope: old_scope, oauth_tokens: old_tokens)
    @agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(:gmail),
      user: @owner, name: "gmail", enabled: true, oauth_scope: McpServer::GmailGrant::SEARCH_SCOPE,
      oauth_tokens: { "access_token" => "synthetic-search", "scope" => McpServer::GmailGrant::SEARCH_SCOPE, "signed_in_at" => 1 },
      gmail_grant: { "agent_id" => @agent.id, "conversation_id" => @agent.conversation.id,
        "workspace_id" => @agent.workspace_id, "email" => @owner.email })

    assert_not workspace_gmail.covered_by_thread?
    assert workspace_gmail.outgrown_scope?
    assert workspace_gmail.resumable_by?(@owner)
    assert McpServer::Google.new(workspace_gmail).reconnect_refusal("archive_threads")
  end

  test "when every thread switches off an outgrown workspace connector with no replacement, it is not covered and does not retire" do
    @other.destroy!
    old_scope = "https://www.googleapis.com/auth/drive.file"
    old_tokens = { "access_token" => "synthetic-old", "refresh_token" => "synthetic-old-refresh", "scope" => old_scope, "signed_in_at" => 1 }
    workspace_drive = @agent.workspace.mcp_servers.create!(**McpServer.gallery_attributes(:drive),
      user: @owner, name: "drive", oauth_scope: old_scope, oauth_tokens: old_tokens)
    @agent.conversation.mcp_servers.create!(user: @owner, name: "drive", enabled: false)

    assert_not workspace_drive.covered_by_thread?
    assert workspace_drive.enabled?
    assert workspace_drive.outgrown_scope?
    assert workspace_drive.resumable_by?(@owner)
    assert McpServer::Google.new(workspace_drive).reconnect_refusal("edit_document")
  end

  test "an outgrown workspace Gmail stays on while a branch conversation still falls back to it, and retires once the branch is covered too" do
    @other.destroy!
    branch = @agent.conversation.branches.create!(agent: @agent, title: "Side thread", request_id: "r-branch")
    old_scope = "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose"
    old_tokens = { "access_token" => "synthetic-old", "refresh_token" => "synthetic-old-refresh", "scope" => old_scope, "signed_in_at" => 1 }
    workspace_gmail = @agent.workspace.mcp_servers.create!(**McpServer.gallery_attributes(:gmail),
      user: @owner, name: "gmail", oauth_scope: old_scope, oauth_tokens: old_tokens)
    assert_includes branch.connectors, workspace_gmail

    connect_by_link("gmail")
    assert_response :ok
    assert workspace_gmail.reload.enabled?, "stays on while a branch still falls back to it"
    assert_not workspace_gmail.covered_by_thread?
    assert workspace_gmail.outgrown_scope?
    assert_includes branch.reload.connectors, workspace_gmail

    branch.mcp_servers.create!(user: @owner, name: "gmail", enabled: false)
    assert workspace_gmail.reload.covered_by_thread?
    assert_not workspace_gmail.outgrown_scope?

    @agent.conversation.mcp_servers.find_by!(name: "gmail").destroy!
    connect_by_link("gmail")
    assert_response :ok
    assert_not workspace_gmail.reload.enabled?, "retires once no branch falls back to it"
    assert_equal old_tokens, workspace_gmail.oauth_tokens, "grant preserved"
  end

  {
    gmail: {
      old_scope: "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose",
      granted: "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose",
      missing: [ "https://www.googleapis.com/auth/gmail.modify" ],
      returned: "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose https://www.googleapis.com/auth/gmail.modify"
    },
    drive: {
      old_scope: "https://www.googleapis.com/auth/drive.file",
      granted: "https://www.googleapis.com/auth/drive.file openid #{EMAIL_SCOPE}",
      missing: [ "https://www.googleapis.com/auth/drive" ],
      returned: "https://www.googleapis.com/auth/drive.file https://www.googleapis.com/auth/drive openid #{EMAIL_SCOPE}"
    },
    calendar: {
      old_scope: "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
      granted: "https://www.googleapis.com/auth/calendar.calendarlist.readonly openid #{EMAIL_SCOPE}",
      missing: [ "https://www.googleapis.com/auth/calendar.events" ],
      returned: "https://www.googleapis.com/auth/calendar.calendarlist.readonly https://www.googleapis.com/auth/calendar.events openid #{EMAIL_SCOPE}"
    }
  }.each do |service, spec|
    test "a thread #{service} granted too little re-signs through its own link, asking only for what's missing" do
      old_tokens = { "access_token" => "synthetic-old", "refresh_token" => "synthetic-old-refresh", "scope" => spec[:granted], "signed_in_at" => 1 }
      connector = @agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(service),
        user: @owner, name: service.to_s, enabled: true, oauth_scope: spec[:old_scope], oauth_tokens: old_tokens)
      assert_nil Tool::LinkToConnect.new(Invocation.new(conversation: @agent.conversation, arguments: { "service" => service.to_s })).refusal

      path = link_path(service.to_s)
      admitted do
        get path
        assert_response :ok
        post path, headers: SAME
        assert_response :see_other
        authorization = URI(response.location)
        query = URI.decode_www_form(authorization.query).to_h
        requested = query.fetch("scope").split.sort
        assert_equal spec[:missing], requested, "asks Google only for what is missing"
        assert_equal GoogleAccountStart.missing_start_scope(connector).split.sort, requested
        assert_empty requested & DurableAssistants::Google::AccountGrant.scope_names(spec[:granted]), "does not re-ask already granted scopes"
        assert_not_equal GoogleAccountStart.gallery_start_scope(connector).split.sort, requested unless service == :gmail
        assert_equal "true", query.fetch("include_granted_scopes")

        stub_request(:post, TOKEN).to_return(body: { access_token: ACCESS, refresh_token: "synthetic-refresh", expires_in: 3600,
          token_type: "Bearer", scope: spec[:returned] }.to_json)
        stub_request(:get, PROFILE).to_return(body: { emailAddress: @owner.email }.to_json)
        stub_request(:get, USER_INFO).to_return(body: { email: @owner.email, email_verified: true, sub: "google-subject" }.to_json)
        get "/connectors/callback", params: { state: query.fetch("state"), code: CODE, iss: "https://accounts.google.com" }
      end

      assert_response :ok
      assert_equal 1, @agent.conversation.mcp_servers.where(name: service.to_s).count, "updates the same thread connector"
      connector.reload
      assert connector.enabled?
      assert_equal ACCESS, connector.oauth_tokens["access_token"]
      assert_equal McpServer.gallery_attributes(service)[:oauth_scope], connector.oauth_scope
      assert_not connector.outgrown_scope?
      assert_match "already connected", Tool::LinkToConnect.new(Invocation.new(conversation: @agent.conversation, arguments: { "service" => service.to_s })).refusal.to_s

      admitted { get path }
      assert_response :gone, "once full scopes are granted, the link is spent"
    end
  end

  test "a Gmail re-sign accepts Google's union with Drive already granted to this client, and refuses any scope outside the gallery" do
    old_scope = "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose"
    old_tokens = { "access_token" => "synthetic-old", "refresh_token" => "synthetic-old-refresh", "scope" => old_scope, "signed_in_at" => 1 }
    gmail = @agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(:gmail),
      user: @owner, name: "gmail", enabled: true, oauth_scope: old_scope, oauth_tokens: old_tokens)

    path = link_path("gmail")
    admitted do
      post path, headers: SAME
      assert_response :see_other
      query = URI.decode_www_form(URI(response.location).query).to_h
      stub_request(:post, TOKEN).to_return(body: { access_token: ACCESS, refresh_token: "synthetic-refresh", expires_in: 3600,
        token_type: "Bearer", scope: "#{old_scope} https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/cloud-platform" }.to_json)
      get "/connectors/callback", params: { state: query.fetch("state"), code: CODE, iss: "https://accounts.google.com" }
    end
    assert_response :unprocessable_content, "a scope outside the gallery is refused"
    assert_equal old_tokens, gmail.reload.oauth_tokens

    admitted do
      post path, headers: SAME
      assert_response :see_other
      query = URI.decode_www_form(URI(response.location).query).to_h
      stub_request(:post, TOKEN).to_return(body: { access_token: ACCESS, refresh_token: "synthetic-refresh", expires_in: 3600,
        token_type: "Bearer", scope: "#{old_scope} https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/drive" }.to_json)
      stub_request(:get, PROFILE).to_return(body: { emailAddress: @owner.email }.to_json)
      get "/connectors/callback", params: { state: query.fetch("state"), code: CODE, iss: "https://accounts.google.com" }
    end
    assert_response :ok, "Google's union with another gallery scope granted to this client is accepted"
    assert_equal ACCESS, gmail.reload.oauth_tokens["access_token"]
    assert_equal McpServer.gallery_attributes(:gmail)[:oauth_scope], gmail.oauth_scope
    assert_not gmail.outgrown_scope?
  end

  test "a thread re-sign refuses a still-partial or unrelated scope, and cannot hijack a search-only Gmail grant" do
    old_tokens = { "access_token" => "synthetic-old", "refresh_token" => "synthetic-old-refresh",
      "scope" => "https://www.googleapis.com/auth/drive.file openid #{EMAIL_SCOPE}", "signed_in_at" => 1 }
    drive = @agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(:drive),
      user: @owner, name: "drive", enabled: true, oauth_scope: "https://www.googleapis.com/auth/drive.file", oauth_tokens: old_tokens)

    [ "https://www.googleapis.com/auth/drive.file openid #{EMAIL_SCOPE}",
      "https://www.googleapis.com/auth/drive openid #{EMAIL_SCOPE} https://www.googleapis.com/auth/cloud-platform" ].each do |bad_scope|
      path = link_path("drive")
      admitted do
        post path, headers: SAME
        assert_response :see_other
        query = URI.decode_www_form(URI(response.location).query).to_h
        stub_request(:post, TOKEN).to_return(body: { access_token: ACCESS, refresh_token: "synthetic-refresh", expires_in: 3600,
          token_type: "Bearer", scope: bad_scope }.to_json)
        get "/connectors/callback", params: { state: query.fetch("state"), code: CODE, iss: "https://accounts.google.com" }
      end
      assert_response :unprocessable_content
      assert_equal old_tokens, drive.reload.oauth_tokens, "existing grant stays intact"
    end

    @agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(:gmail),
      user: @owner, name: "gmail", enabled: true, oauth_scope: McpServer::GmailGrant::SEARCH_SCOPE,
      oauth_tokens: { "access_token" => "synthetic-search", "scope" => McpServer::GmailGrant::SEARCH_SCOPE, "signed_in_at" => 1 },
      gmail_grant: { "agent_id" => @agent.id, "conversation_id" => @agent.conversation.id,
        "workspace_id" => @agent.workspace_id, "email" => @owner.email })
    admitted do
      get link_path("gmail")
      assert_response :gone
      post link_path("gmail"), headers: SAME
      assert_response :gone
    end
  end

  private
    def admitted(&) = with_setting(:access, :emails, [ @owner.email ], &)

    def link_path(service) = URI(Tool::LinkToConnect.link(@agent, service)).path

    # Opens her link with no sign-in, presses its button, and comes back from Google as `email`.
    def connect_by_link(service, path: link_path(service), email: @owner.email)
      admitted do
        get path
        assert_response :ok
        post path, headers: SAME
        assert_response :see_other
        finish(URI(response.location), service, email)
      end
      @agent.conversation.mcp_servers.find_by(name: service)&.reload
    end

    def finish(authorization, service, email)
      query = URI.decode_www_form(authorization.query).to_h
      scope = query.fetch("scope")
      stub_request(:post, TOKEN).to_return(body: { access_token: ACCESS, refresh_token: "synthetic-refresh", expires_in: 3600,
        token_type: "Bearer", scope: service == "gmail" ? scope : "#{scope} #{EMAIL_SCOPE}" }.to_json)
      stub_request(:get, PROFILE).to_return(body: { emailAddress: email }.to_json)
      stub_request(:get, USER_INFO).to_return(body: { email: email, email_verified: true, sub: "google-subject" }.to_json)
      get "/connectors/callback", params: { state: query.fetch("state"), code: CODE, iss: "https://accounts.google.com" }
    end
end
