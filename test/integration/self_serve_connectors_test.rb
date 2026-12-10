require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/bluebubbles_test_helper"
require_relative "../test_helpers/concourse_test_helper"
require_relative "../test_helpers/mcp_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# Decision 2: a self-serve workspace has no connector or channel that
# sends to people, beside its own email and texts, which share a daily cap on
# new recipients (Workspace::OutboundContact). Read-only connectors stay, and
# Gmail and Google Calendar connect too: Gmail to read and draft, never send.
class SelfServeConnectorsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include AgentTestHelper
  include BluebubblesTestHelper
  include ConcourseTestHelper
  include McpTestHelper
  include PassboltTestHelper

  READ_AND_COMPOSE = "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose"
  GMAIL_TOOLS = %w[ search_threads get_thread get_message get_attachment list_labels list_drafts get_draft create_draft update_draft
    send_draft send_message delete_draft archive_threads ].freeze

  setup do
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @workspace = @user.personal_workspace
    @agent = @workspace.agents.sole
  end

  test "new workspace inherits self-serve from the current workspace, not from the form" do
    post workspaces_path, params: { workspace: { name: "Ordinary", self_serve: "1" } }
    assert_not @user.owned_workspaces.find_by!(name: "Ordinary").self_serve?

    @workspace.update!(self_serve: true)
    get workspace_path(@workspace)
    # Her one workspace is her account: New workspace is not found from it.
    get new_workspace_path
    assert_response :not_found
    post workspaces_path, params: { workspace: { name: "Self-serve team", self_serve: "0" } }
    assert_response :not_found
    assert_nil @user.owned_workspaces.find_by(name: "Self-serve team")
    made = Workspace.make(name: "Self-serve team", owner: @user, source: @workspace)
    assert made.self_serve?
  end

  # The decision: the ordinary workspace's owner let this person in, so
  # what they make from there is that owner's concern. No flag on the person.
  test "accepted route: from an ordinary workspace they belong to, a self-serve owner makes an ordinary workspace" do
    @workspace.update!(self_serve: true)
    team = Workspace.make(name: "Ordinary team", owner: create_user(name: "Trusted owner"))
    team.memberships.create!(user: @user, role: "member")

    get workspace_path(team)
    post workspaces_path, params: { workspace: { name: "Made from the team" } }
    made = @user.owned_workspaces.find_by!(name: "Made from the team")
    assert_redirected_to workspace_path(made)
    assert_not made.self_serve?
  end

  {
    chat: "send_message", slack: "slack_send_message", x: "create_post",
    linear: "create_comment", notion: "create_comment", github: "add_issue_comment"
  }.each do |provider, tool|
    test "self-serve cannot connect or use #{provider}, including an existing connection" do
      attrs = McpServer.gallery_attributes(provider)
      connector = connected(attrs, tool, name: provider.to_s)
      wire_name = "mcp__#{provider}__#{tool}"
      assert_includes offered_tools, wire_name
      @workspace.update!(self_serve: true)

      refute_includes offered_tools, wire_name
      assert_nil @agent.reload.conversation.tool(wire_name)
      get connector_path(connector)
      assert_select "p", text: /not available in self-serve workspaces/i
      assert_select "form[action=?]", connector_sign_in_path(connector), count: 0

      assert_no_difference "@workspace.mcp_servers.count" do
        post connectors_path, params: { connector: { gallery: provider, name: "another", enabled: "0", token: connector.token } }
      end
      assert_match(/not available in self-serve workspaces/i, flash[:alert])
    end
  end

  test "self-serve refuses arbitrary MCP, and pasting Gmail's address gets the narrowed Gmail" do
    connector = connected({ url: "https://mcp.example.test/mcp" }, "send_message")
    @workspace.update!(self_serve: true)
    refute_includes offered_tools, "mcp__#{connector.name}__send_message"

    assert_no_difference "@workspace.mcp_servers.count" do
      post connectors_path, params: { connector: { name: "another", url: connector.url, enabled: "0" } }
      assert_match(/not available in self-serve workspaces/i, flash[:alert])
    end
    gmail = McpServer.gallery_attributes(:gmail).fetch(:url)
    post connectors_path, params: { connector: { json: { mcpServers: { renamed: { url: gmail, enabled: false } } }.to_json } }
    assert_equal READ_AND_COMPOSE, @workspace.mcp_servers.find_by!(name: "renamed").oauth_scope
  end

  test "self-serve connects Gmail to read and draft, at gmail.readonly and gmail.compose, and it never sends" do
    @workspace.update!(self_serve: true)
    added = @workspace.mcp_servers.create!(McpServer.gallery_attributes(:gmail).merge(name: "added", user: @user))
    assert_equal READ_AND_COMPOSE, added.oauth_scope

    @workspace.update!(self_serve: false)
    gmail = connected(McpServer.gallery_attributes(:gmail), *GMAIL_TOOLS, name: "gmail")
    @workspace.update!(self_serve: true)
    reads_and_drafts = %w[ search_threads get_thread get_message get_attachment list_labels list_drafts get_draft create_draft update_draft ]
    assert_equal reads_and_drafts.map { "mcp__gmail__#{it}" }.sort, offered_tools.grep(/\Amcp__gmail__/).sort
    %w[ send_message send_draft delete_draft archive_threads ].each do |name|
      assert_raises(Tool::Refusal) { gmail.reload.call_tool(name, {}) }
    end
    assert_equal READ_AND_COMPOSE, gmail.self_serve_oauth_scope, "an earlier Gmail signs in again without gmail.modify"
  end

  test "self-serve Calendar signs in for the gallery's full Calendar scope, and Drive asks for drive.file" do
    @workspace.update!(self_serve: true)
    calendar = @workspace.mcp_servers.create!(McpServer.gallery_attributes(:calendar).merge(name: "calendar", user: @user))
    drive = @workspace.mcp_servers.create!(McpServer.gallery_attributes(:drive).merge(name: "drive", user: @user))

    assert_equal %w[ calendar.calendarlist.readonly calendar.events ].map { "https://www.googleapis.com/auth/#{it}" },
      calendar.oauth_scope.split.sort
    assert_equal "https://www.googleapis.com/auth/drive.file", drive.oauth_scope
  end

  test "self-serve Calendar adds and changes events but cannot RSVP or delete, and Drive cannot share a file" do
    calendar = connected(McpServer.gallery_attributes(:calendar), *%w[ list_events create_event update_event respond_to_event delete_event ], name: "calendar")
    drive = connected(McpServer.gallery_attributes(:drive), "share_file", name: "drive")
    refused = %w[ mcp__calendar__respond_to_event mcp__calendar__delete_event mcp__drive__share_file ]
    assert_empty refused - offered_tools
    @workspace.update!(self_serve: true)

    assert_empty refused & offered_tools
    assert_empty %w[ mcp__calendar__list_events mcp__calendar__create_event mcp__calendar__update_event ] - offered_tools
    assert_raises(Tool::Refusal) { calendar.reload.call_tool("respond_to_event", {}) }
    assert_raises(Tool::Refusal) { calendar.reload.call_tool("delete_event", {}) }
    assert_raises(Tool::Refusal) { drive.reload.call_tool("share_file", {}) }
    assert_nil calendar.reload.refresh_error, "a refused tool is not a broken connector"
  end

  # A self-serve owner connects Google's three only. One connected before keeps working.
  test "self-serve no longer connects IMAP headers, and one connected before keeps working" do
    headers = connected(McpServer.gallery_attributes(:imap, host: "imap.example.test", username: "reader@example.test"), "search_headers", name: "headers")
    @workspace.update!(self_serve: true)
    assert_no_difference "@workspace.mcp_servers.count" do
      post connectors_path, params: { connector: { gallery: "imap", name: "more_headers", host: "imap.example.test",
        username: "reader@example.test", token: "synthetic-password" } }
    end
    assert_match(/not available in self-serve workspaces/i, flash[:alert])
    assert_includes offered_tools, "mcp__#{headers.name}__search_headers"
  end

  test "self-serve refuses DeepWiki and Clio, and its own app's client ID for Google's three" do
    @workspace.update!(self_serve: true)
    assert_no_difference "@workspace.mcp_servers.count" do
      post connectors_path, params: { connector: { gallery: "deepwiki", name: "deepwiki", enabled: "0" } }
      assert_match(/not available in self-serve workspaces/i, flash[:alert])
      post connectors_path, params: { connector: { gallery: "clio", name: "clio", vault_entry: "Clio app" } }
      assert_match(/not available in self-serve workspaces/i, flash[:alert])
      post connectors_path, params: { connector: { gallery: "gmail", name: "gmail", client_id: "own-id", client_secret: "own-secret" } }
      assert_match(/own app/i, flash[:alert])
    end
    assert_not_includes Tool::LinkToConnect.services(Workspace.find(@workspace.id)), "deepwiki"

    @workspace.update!(self_serve: false)
    assert_difference("@workspace.mcp_servers.count") { post connectors_path, params: { connector: { gallery: "deepwiki", name: "deepwiki", enabled: "0" } } }
    assert_includes Tool::LinkToConnect.services(Workspace.find(@workspace.id)), "deepwiki"
  end

  HIDDEN = %w[ linear notion chat imap x slack github deepwiki ].freeze

  test "a self-serve owner's Connections page offers Gmail, Google Calendar and Google Drive and Docs only" do
    @workspace.update!(self_serve: true)
    with_setting(:app, :google_unverified, true) do
      get workspace_connectors_path(@workspace)
    end
    assert_response :ok
    assert_select "title", text: /\AConnections/
    assert_select "h1", text: "Connections", count: 1
    assert_select "p", text: "Let her use your Google account. She reads on her own. What she checks with you first is set under “Before she acts” in Your account."
    assert_no_match(/Other services’ tools/, response.body)
    assert_select "#connectors p", text: "Nothing connected yet. Or text her “connect my Gmail” and she’ll send you the link."
    %w[ gmail calendar drive ].each { assert_select "#gallery_#{it}" }
    assert_select "#gallery_gmail .ui-row__label", text: /\AGmail/
    assert_select "#gallery_calendar .ui-row__label", text: /\AGoogle Calendar/
    assert_select "#gallery_drive .ui-row__label", text: /\AGoogle Drive and Docs/
    assert_select "#gallery_gmail .ui-row__detail", text: "She reads your mail and drafts replies for you to send."
    assert_select "#gallery_calendar .ui-row__detail", text: "She sees your events, and adds and changes them."
    assert_select "#gallery_drive .ui-row__detail", text: "She finds and reads the Drive files you pick for her, and sees who they’re shared with."
    assert_select "#gallery_gmail p", text: /\AGoogle will say it hasn’t verified \S.* yet\. Tap Advanced, then Go to \S.*\.\z/
    HIDDEN.each { assert_select "#gallery_#{it}", count: 0 }
    assert_select "#another_server", count: 0
    assert_select "summary", text: /Your own app’s client ID/, count: 0
    assert_select "p.ui-group__help", text: "Connect takes you to Google to sign in, then back here."
    assert_no_match(/every agent can use its tools/, response.body)
    assert_no_match(/\bConnectors\b/, css_select("h1, title").map(&:text).join(" "))
  end

  test "each Google card a self-serve owner sees connects: Connect saves it and goes on to sign in, with no refusal" do
    @workspace.update!(self_serve: true)
    stub_request(:post, /googleapis\.com/).to_return(status: 503) # Google's servers, past this test's reach
    %w[ gmail calendar drive ].each do |name|
      assert_difference("@workspace.mcp_servers.count", 1, name) do
        post connectors_path(workspace_id: @workspace.id), params: { connector: { name: name, gallery: name } }
      end
      assert_response :redirect
      assert_no_match(/not available|isn't available/, flash[:alert].to_s, name)
      assert_predicate @workspace.mcp_servers.find_by!(name: name), :enabled?, name
    end
  end

  test "a self-serve owner's connected row names no tools" do
    connected(McpServer.gallery_attributes(:gmail), "search_threads", name: "gmail")
    @workspace.update!(self_serve: true)
    get workspace_connectors_path(@workspace)
    assert_select "#connectors .ui-row", text: /Gmail/
    assert_select "#connectors .ui-row__detail", text: /tool/, count: 0
  end

  test "an ordinary workspace's Connectors page is unchanged" do
    connected(McpServer.gallery_attributes(:gmail), "search_threads", name: "gmail")
    get workspace_connectors_path(@workspace)
    assert_select "h1", text: "Connectors"
    assert_select "p", text: /Other services’ tools, for every one of/
    assert_select "#connectors .ui-row__detail", text: /1 tool/
    HIDDEN.each { assert_select "#gallery_#{it}" }
    assert_select "#another_server"
    assert_select "summary", text: /Your own app’s client ID/
    assert_select "p.ui-group__help", text: "Connect takes you to the service to sign in, then back here."
    assert_select "#gallery_gmail .ui-row__detail", text: "Search and read your mail, draft replies and send."

    @workspace.mcp_servers.destroy_all
    get workspace_connectors_path(@workspace)
    assert_select "#connectors p", text: "No connectors yet. Connect a service below, and every agent can use its tools."
  end

  test "self-serve cannot switch on iMessage or use any previously enabled BlueBubbles tools" do
    install_bluebubbles_settings
    @agent.update!(tool_names: @agent.tool_names | %w[ imessage_send imessage_history ])
    assert_includes offered_tools, "imessage_send"
    @workspace.update!(self_serve: true)

    assert_empty offered_tools.grep(/\Aimessage_/)
    get agent_tools_path(@agent)
    assert_response :not_found
    patch agent_tool_path(@agent, "imessage_chats"), params: { on: "1" }
    assert_response :not_found
    refute_includes @agent.reload.tool_names, "imessage_chats"
  ensure
    remove_bluebubbles_settings
  end

  test "self-serve cannot configure Campfire or use the tools of a saved bot" do
    with_setting(:campfire, :url, "https://campfire.example.test") do
      bot = @agent.create_campfire_bot!(bot_key: "4-synthetic")
      assert_includes offered_tools, "campfire_say"
      @workspace.update!(self_serve: true)
      assert_empty offered_tools.grep(/\Acampfire_/)
      patch agent_campfire_bot_path(@agent), params: { campfire_bot: { bot_key: "5-synthetic" } }
      assert_match(/not available in self-serve workspaces/i, flash[:alert])
      assert_equal "4-synthetic", bot.reload.bot_key

      get agent_channels_path(@agent)
      assert_select "#campfire", count: 0
      assert_select "#unavailable_channels", count: 0
    end
  end

  test "a self-serve agent is never made a Campfire bot, on its own or from its Channels" do
    @workspace.update!(self_serve: true)
    with_setting(:campfire, :url, "https://campfire.example.test") do
      with_setting(:campfire, :admin_email, "admin@example.test") do
        with_setting(:campfire, :admin_password, "synthetic-password") do
          fresh = @user.start_agent("Fresh")
          perform_enqueued_jobs(only: CampfireBotJob)
          assert_nil fresh.reload.campfire_bot

          post agent_campfire_bot_path(fresh)
          assert_redirected_to agent_channels_path(fresh)
          assert_match(/not available in self-serve workspaces/i, flash[:alert])
          assert_nil fresh.reload.campfire_bot
        end
      end
    end
  end

  test "self-serve cannot join Concourse or use its saved network tools" do
    with_setting(:concourse, :origin, ORIGIN) do
      with_setting(:concourse, :token_url, TOKEN_URL) do
        create_concourse_agent(@agent)
        assert_includes offered_tools, "concourse_send"
        @workspace.update!(self_serve: true)
        assert_empty offered_tools.grep(/\Aconcourse_/)
        post agent_concourse_join_path(@agent)
        assert_redirected_to agent_channels_path(@agent)
        assert_match(/not available in self-serve workspaces/i, flash[:alert])
        assert_nil session[:concourse_join]
        get new_agent_concourse_join_path(@agent)
        assert_redirected_to agent_channels_path(@agent)

        get agent_channels_path(@agent)
        assert_select "#concourse", count: 0
        assert_select "#unavailable_channels", count: 0
      end
    end
  end

  test "self-serve cannot configure Telegram or use its saved bot's tools" do
    install_fake_passbolt(name: "Assistant bot", uri: "https://api.telegram.org", password: "123456:synthetic-bot-token")
    bot = @agent.create_telegram_bot!(vault_entry: "Assistant bot")
    assert_includes offered_tools, "telegram_send"
    @workspace.update!(self_serve: true)
    assert_empty offered_tools.grep(/\Atelegram_/)
    patch agent_telegram_bot_path(@agent), params: { telegram_bot: { vault_entry: "Other bot" } }
    assert_match(/not available in self-serve workspaces/i, flash[:alert])
    assert_equal "Assistant bot", bot.reload.vault_entry
    assert_not bot.tap { it.vault_entry = "Other bot" }.valid?, "nor through the model"

    get agent_channels_path(@agent)
    assert_select "#telegram", count: 0
    assert_select "#unavailable_channels", count: 0
  ensure
    remove_fake_passbolt
  end

  test "self-serve turns off every built-in tool that reaches people past the cap, and the switch cannot turn one back on" do
    blocked = %w[ place_call imessage_chats imessage_history imessage_attachment imessage_send telegram_send telegram_pin telegram_file telegram_messages
      campfire_say campfire_history campfire_rooms campfire_make_room campfire_delete_room
      concourse_find concourse_get concourse_send concourse_reply join_concourse call_api_with_saved_key
      phone_number_settings change_phone_number_settings ]
    assert_empty blocked.select { @workspace.tool_off?(it) }
    @workspace.update!(self_serve: true)
    assert_equal blocked, blocked.select { @workspace.tool_off?(it) }
    assert_not @workspace.tool_off?("send_email")
    assert_not @workspace.tool_off?("send_text")

    patch agent_tool_path(@agent, "call_api_with_saved_key"), params: { on: "1" }
    assert_response :not_found
    refute_includes @agent.reload.tool_names, "call_api_with_saved_key"
  end

  # A walk-through: a fresh self-serve workspace offered the office's wiki and CRM,
  # which the guard then refuses. They are not listed or offered there at all.
  test "the office's wiki and CRM are listed in an ordinary workspace, not in a self-serve one" do
    previous = Rails.application.config.x.install_connectors
    Rails.application.config.x.install_connectors = {
      wiki: { url: "http://example-wiki:3000/mcp", api_key: "install-wiki-key", tools: %w[ search ] },
      crm: { url: "http://example-crm:3000/mcp", api_key: "install-crm-key", tools: %w[ search ] }
    }

    get connectors_path
    assert_select "#office_connector_wiki"
    assert_select "#office_connector_crm"
    get workspace_path(@workspace)
    assert_select "#install_connector_wiki"
    assert_select "#install_connector_crm"

    @workspace.update!(self_serve: true)
    get connectors_path
    assert_response :ok
    assert_select "#office_connectors_title", count: 0
    assert_select "#office_connector_wiki", count: 0
    assert_select "#office_connector_crm", count: 0
    get workspace_path(@workspace)
    assert_response :ok
    assert_select "#install_connectors_title", count: 0
    assert_select "#install_connector_wiki", count: 0
    assert_select "#install_connector_crm", count: 0
  ensure
    Rails.application.config.x.install_connectors = previous
  end

  private
    def offered_tools
      definition = @agent.reload.conversation.definition
      (definition.fetch(:tools) + definition.fetch(:lookup, [])).pluck(:name)
    end

    def connected(attrs, *tools, name: "external")
      token = attrs[:url] == McpServer::X::URL ? McpServer::X::KEYS.index_with("synthetic").to_json : "synthetic"
      @workspace.mcp_servers.create!(attrs.merge(name: name, user: @user, token: token, vault_entry: "Synthetic OAuth app",
        tools: tools.map { { "name" => it, "annotations" => { "readOnlyHint" => true }, "input_schema" => { "type" => "object" } } }))
    end
end
