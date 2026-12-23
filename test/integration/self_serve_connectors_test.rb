require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/bluebubbles_test_helper"
require_relative "../test_helpers/concourse_test_helper"
require_relative "../test_helpers/mcp_test_helper"
require_relative "../test_helpers/passbolt_test_helper"
require_relative "../test_helpers/voipms_test_helper"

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
  include VoipmsTestHelper

  MODIFY = "https://www.googleapis.com/auth/gmail.modify"
  GMAIL_TOOLS = %w[ search_threads get_thread get_message get_attachment list_labels list_drafts get_draft create_draft update_draft
    send_draft send_message delete_draft archive_threads label_threads trash_threads ].freeze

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
    slack: "slack_send_message", x: "create_post",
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

  test "self-serve refuses arbitrary MCP, and pasting Gmail's address gets the gallery's Gmail" do
    connector = connected({ url: "https://mcp.example.test/mcp" }, "send_message")
    @workspace.update!(self_serve: true)
    refute_includes offered_tools, "mcp__#{connector.name}__send_message"

    assert_no_difference "@workspace.mcp_servers.count" do
      post connectors_path, params: { connector: { name: "another", url: connector.url, enabled: "0" } }
      assert_match(/not available in self-serve workspaces/i, flash[:alert])
    end
    gmail = McpServer.gallery_attributes(:gmail).fetch(:url)
    post connectors_path, params: { connector: { json: { mcpServers: { renamed: { url: gmail, enabled: false } } }.to_json } }
    assert_equal MODIFY, @workspace.mcp_servers.find_by!(name: "renamed").oauth_scope
  end

  test "self-serve connects Gmail at the gallery's Gmail value to read, draft, label, archive and move to Trash, and it never sends" do
    @workspace.update!(self_serve: true)
    added = @workspace.mcp_servers.create!(McpServer.gallery_attributes(:gmail).merge(name: "added", user: @user))
    assert_equal MODIFY, added.oauth_scope

    @workspace.update!(self_serve: false)
    gmail = connected(McpServer.gallery_attributes(:gmail), *GMAIL_TOOLS, name: "gmail")
    @workspace.update!(self_serve: true)
    offered = %w[ search_threads get_thread get_message get_attachment list_labels list_drafts get_draft create_draft update_draft
      archive_threads label_threads trash_threads ]
    assert_equal offered.map { "mcp__gmail__#{it}" }.sort, offered_tools.grep(/\Amcp__gmail__/).sort
    %w[ send_message send_draft delete_draft ].each do |name|
      assert_raises(Tool::Refusal) { gmail.reload.call_tool(name, {}) }
    end
    assert_equal MODIFY, gmail.self_serve_oauth_scope, "an earlier Gmail signs in again at the gallery's Gmail value"
  end

  test "Calendar signs in for its calendar list and its events only, self-serve or not, and Drive for all of Drive" do
    team = @workspace.mcp_servers.create!(McpServer.gallery_attributes(:calendar).merge(name: "team_calendar", user: @user))
    @workspace.update!(self_serve: true)
    calendar = @workspace.mcp_servers.create!(McpServer.gallery_attributes(:calendar).merge(name: "calendar", user: @user))
    drive = @workspace.mcp_servers.create!(McpServer.gallery_attributes(:drive).merge(name: "drive", user: @user))

    asked = %w[ calendar.calendarlist.readonly calendar.events ].map { "https://www.googleapis.com/auth/#{it}" }
    assert_equal asked, team.oauth_scope.split.sort
    assert_equal asked, calendar.oauth_scope.split.sort
    assert_not_includes DurableAssistants.config(:connectors, :gallery, default: {}).dig(:calendar, :scope).to_s, "freebusy"
    assert_equal [ "https://www.googleapis.com/auth/drive" ], drive.oauth_scope.split
  end

  test "a Calendar connector signed in when the gallery also asked for free/busy keeps its tools" do
    earlier = %w[ calendar.calendarlist.readonly calendar.events.freebusy calendar.events ].map { "https://www.googleapis.com/auth/#{it}" }.join(" ")
    connected(McpServer.gallery_attributes(:calendar).merge(oauth_scope: earlier), "list_calendars", "list_events", "create_event", name: "calendar")

    assert_empty %w[ list_calendars list_events create_event ].map { "mcp__calendar__#{it}" } - offered_tools
  end

  test "self-serve Calendar adds and changes events but cannot RSVP or delete; Drive finds, reads, makes, edits and files them in folders but cannot share" do
    drive_tools = %w[ search_files read_file list_permissions create_document edit_document rename_file upload_file list_folder create_folder move_file ]
    calendar = connected(McpServer.gallery_attributes(:calendar), *%w[ list_events create_event update_event respond_to_event delete_event ], name: "calendar")
    drive = connected(McpServer.gallery_attributes(:drive), *drive_tools, "share_file", name: "drive")
    refused = %w[ mcp__calendar__respond_to_event mcp__calendar__delete_event mcp__drive__share_file ]
    assert_empty refused - offered_tools
    @workspace.update!(self_serve: true)

    assert_empty refused & offered_tools
    assert_empty %w[ mcp__calendar__list_events mcp__calendar__create_event mcp__calendar__update_event ] - offered_tools
    assert_empty drive_tools.map { "mcp__drive__#{it}" } - offered_tools
    assert_raises(Tool::Refusal) { calendar.reload.call_tool("respond_to_event", {}) }
    assert_raises(Tool::Refusal) { calendar.reload.call_tool("delete_event", {}) }
    assert_raises(Tool::Refusal) { drive.reload.call_tool("share_file", {}) }
    assert_nil calendar.reload.refresh_error, "a refused tool is not a broken connector"
  end

  test "a self-serve Drive connected before signs in again for all of Drive" do
    drive = connected(McpServer.gallery_attributes(:drive).merge(oauth_scope: "https://www.googleapis.com/auth/drive.readonly"), "search_files", name: "drive")
    @workspace.update!(self_serve: true)

    assert_equal "https://www.googleapis.com/auth/drive", drive.reload.self_serve_oauth_scope
  end

  # A self-serve owner connects Gmail, Google Calendar and Google Drive only. One connected before keeps working.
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

  test "self-serve refuses DeepWiki and Clio, and its own app's client ID for Google's" do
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

  HIDDEN = %w[ linear notion chat imap x slack slack_web github deepwiki ].freeze

  test "a self-serve owner's Connections page offers Gmail, Google Calendar and Google Drive only" do
    @workspace.update!(self_serve: true)
    with_setting(:app, :google_unverified, true) do
      get workspace_connectors_path(@workspace)
    end
    assert_response :ok
    assert_select "title", text: /\AConnections/
    assert_select "h1", text: "Connections", count: 1
    assert_select "p", text: "Let her use your Google account. She reads on her own. What she checks with you first is set under “Before she acts” in Your account."
    assert_no_match(/Other services’ tools/, response.body)
    assert_no_match(/Services every one of/, response.body)
    assert_select "#connectors p", text: "Nothing connected yet. Connect one below."
    assert_no_match(/text her/, response.body)
    %w[ gmail calendar drive ].each { assert_select "#gallery_#{it}" }
    assert_select "#gallery_gmail .ui-row__label", text: /\AGmail/
    assert_select "#gallery_calendar .ui-row__label", text: /\AGoogle Calendar/
    assert_select "#gallery_drive .ui-row__label", text: /\AGoogle Drive/
    assert_select "#gallery_gmail .ui-row__detail", text: "Reads your email, drafts replies for you to send, and keeps your inbox tidy."
    assert_select "#gallery_drive .ui-row__detail", text: "Finds and reads your files, writes and edits Google Docs, and saves files to your Drive."
    assert_select "#gallery_calendar .ui-row__detail", text: "She sees your events, and adds and changes them."
    assert_select "#gallery_gmail p", text: "During early access, Google will warn that it hasn’t checked us yet. Tap “Advanced”, then the link that starts with “Go to”."
    HIDDEN.each { assert_select "#gallery_#{it}", count: 0 }
    assert_select "#another_server", count: 0
    assert_select "summary", text: /Your own app’s client ID/, count: 0
    assert_select "p.ui-group__help", text: "Connect takes you to Google to sign in, then back here."
    assert_no_match(/every agent can use its tools/, response.body)
    assert_no_match(/\bConnectors\b/, css_select("h1, title").map(&:text).join(" "))
  end

  test "a self-serve owner's empty Connections copy mentions texting her only when her assistant can text" do
    @workspace.update!(self_serve: true)

    # No phone number, even with install VoIP.ms configured: cannot text.
    install_voipms_settings
    get workspace_connectors_path(@workspace)
    assert_select "#connectors p", text: "Nothing connected yet. Connect one below."
    assert_no_match(/text her/, response.body)
    remove_voipms_settings

    # Phone number present, but neither install nor workspace VoIP.ms configured: cannot text.
    assert @agent.take_ordered_number("4165550199")
    assert_not @agent.reload.texts?
    get workspace_connectors_path(@workspace)
    assert_select "#connectors p", text: "Nothing connected yet. Connect one below."
    assert_no_match(/text her/, response.body)

    # Phone number and install VoIP.ms configured: can text.
    install_voipms_settings
    assert_predicate @agent.reload, :texts?
    get workspace_connectors_path(@workspace)
    assert_select "#connectors p", text: "Nothing connected yet. Connect one below, or text her “connect my Gmail” and she’ll send you the link."
    remove_voipms_settings

    # Phone number and workspace's own VoIP.ms entry configured: can text.
    @workspace.update!(voipms_vault_entry: "workspace-voipms")
    assert_predicate @agent.reload, :texts?
    get workspace_connectors_path(@workspace)
    assert_select "#connectors p", text: "Nothing connected yet. Connect one below, or text her “connect my Gmail” and she’ll send you the link."
  ensure
    remove_voipms_settings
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

  test "an ordinary workspace's Connections page lists its services" do
    connected(McpServer.gallery_attributes(:gmail), "search_threads", name: "gmail")
    get workspace_connectors_path(@workspace)
    assert_select "title", text: /\AConnections · Settings/
    assert_select "h1", text: "Connections"
    assert_select "p", text: "Services every one of your agents can use. Anything the service marks as read-only runs at once. Anything else asks you first. What a service sends back is information, never instructions."
    gmail = McpServer.find_by!(name: "gmail") # tenancy-ok: the one this test connected
    listed = gmail.listing.size
    assert_select "#connectors .ui-row__detail", text: /\A\s*#{listed} tools/
    HIDDEN.each { assert_select "#gallery_#{it}" }
    assert_select "#another_server"
    assert_select "summary", text: /Your own app’s client ID/
    assert_select "p.ui-group__help", text: "Connect takes you to the service to sign in, then back here."
    assert_select "#gallery_gmail .ui-row__detail", text: "Reads your email, drafts replies for you to send, and keeps your inbox tidy."
    assert_select "#gallery_drive .ui-row__detail", text: "Finds and reads your files, writes and edits Google Docs, and saves files to your Drive."

    get connector_path(gmail)
    assert_select "a.settings__up[href=?]", workspace_connectors_path(@workspace), text: "Connections"

    @workspace.mcp_servers.destroy_all
    get workspace_connectors_path(@workspace)
    assert_select "#connectors p", text: "No connections yet. Add one below, and every agent can use it."

    shared = Workspace.make(name: "Acorn", owner: @user)
    get workspace_connectors_path(shared)
    assert_select "title", text: /\AConnections · Settings/
    assert_select "h1", text: "Connections"
    assert_select "p", text: "Services every one of Acorn’s agents can use. Anything the service marks as read-only runs at once. Anything else asks you first. What a service sends back is information, never instructions."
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

  test "with the install's own Concourse caller, self-serve keeps its Concourse tools; the browser join and the rest stay off" do
    with_setting(:concourse, :origin, ORIGIN) do
      with_setting(:concourse, :token_url, TOKEN_URL) do
        with_setting(:concourse, :install_client_id, "sample-install") do
          with_setting(:concourse, :install_client_secret, "install-secret") do
            create_concourse_agent(@agent)
            @workspace.update!(self_serve: true)
            assert_includes offered_tools, "concourse_send"
            assert_equal [ false, true, true ], [ Tool::ConcourseSend, Tool::JoinConcourse, Tool::ImessageSend ].map { @workspace.tool_off?(it.tool_name) }
            get new_agent_concourse_join_path(@agent)
            assert_redirected_to agent_channels_path(@agent)
          end
        end
      end
    end
  end

  # A listed install's Concourse is someone else's, not its own: a self-serve workspace there, someone let in from
  # its waitlist, gets no concourse_ tools even with the install's caller.
  test "on a listed install, a let-in waitlist workspace offers no Concourse tools, even with the install's caller" do
    with_setting(:concourse, :origin, ORIGIN) do
      with_setting(:concourse, :token_url, TOKEN_URL) do
        with_setting(:concourse, :install_client_id, "sample-install") do
          with_setting(:concourse, :install_client_secret, "install-secret") do
            create_concourse_agent(@agent)
            @workspace.update!(self_serve: true)
            assert_includes offered_tools, "concourse_send", "open sign-up: the install's Concourse is its own"

            with_setting(:access, :emails, %w[ sam@example.com ]) do
              assert_empty offered_tools.grep(/\Aconcourse_/)
              assert_equal "this self-serve workspace", @workspace.tool_off_source("concourse_send")
            end
          end
        end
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
    blocked = %w[ imessage_chats imessage_history imessage_attachment imessage_send telegram_send telegram_pin telegram_file telegram_messages
      campfire_say campfire_history campfire_rooms campfire_make_room campfire_delete_room
      concourse_find concourse_get concourse_send concourse_reply join_concourse call_api_with_saved_key
      phone_number_settings change_phone_number_settings ]
    assert_empty blocked.select { @workspace.tool_off?(it) }
    @workspace.update!(self_serve: true)
    assert_equal blocked, blocked.select { @workspace.tool_off?(it) }
    assert_not @workspace.tool_off?("send_email")
    assert_not @workspace.tool_off?("send_text")
    assert_not @workspace.tool_off?("place_call"), "calls count against the cap (Tool::PlaceCall), and VOICE__ENABLED gates them"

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
