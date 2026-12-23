require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/mcp_test_helper"
require_relative "../test_helpers/imap_server_test_helper"

# Connector evals: each connector a self-serve workspace may add
# (McpServer::SelfServe::TOOLS) runs its basic read through the connector,
# as an assistant calls it, against a stand-in for its service on this
# machine, and passes when the read comes back with what the service gave.
# One test per connector, so the run says which passed and which failed. A
# connector added to self-serve fails here until it has an eval.
class ConnectorEvalsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include McpTestHelper

  JSON_HEADERS = { "Content-Type" => "application/json" }.freeze
  GMAIL = DurableAssistants::Google::GMAIL
  CALENDAR = DurableAssistants::Google::CALENDAR
  DRIVE = DurableAssistants::Google::DRIVE
  CLIO = "https://app.clio.com/api/v4".freeze

  EVALS = {
    gmail: "search_threads",
    imap: "list_mailboxes",
    calendar: "list_calendars",
    drive: "search_files",
    clio: "search_matters",
    slack: "search_messages",
    deepwiki: "read_wiki_structure"
  }.freeze

  setup do
    @user = create_user
    @user.personal_workspace.update!(self_serve: true)
  end

  test "every self-serve connector has an eval of its basic read" do
    assert_equal McpServer::SelfServe::TOOLS.keys.sort, EVALS.keys.sort
    EVALS.each { |kind, read| assert_includes McpServer::SelfServe::TOOLS.fetch(kind), read, "#{kind}'s eval reads with a self-serve tool" }
  end

  test "gmail: search_threads finds a thread" do
    stub_google "#{GMAIL}/threads", threads: [ { id: "t1" } ]
    stub_google "#{GMAIL}/threads/t1", messages: [ { id: "m1", snippet: "Lunch?", payload: { headers: [ { name: "Subject", value: "Lunch" } ] } } ]

    result = read(google(:gmail), "search_threads", query: "lunch")
    assert_equal [ [ "t1", "Lunch" ] ], result["threads"].map { it.values_at("thread_id", "subject") }
  end

  test "imap: list_mailboxes lists the folders with their counts" do
    server = ImapServerTestHelper::ImapServer.new("localhost", { "INBOX" => nil })
    server.deliver("INBOX", "From: sam@example.com\nSubject: Hi\n\nHello")
    saved, McpServer::Imap.ssl = McpServer::Imap.ssl, { cert_store: server.trust }
    connector = connected_before_self_serve { @user.mcp_servers.create!(name: "mail", url: McpServer::Imap.address(host: "localhost", port: server.port, username: "maya@example.com"),
      token: "made-up-password") }

    assert_equal [ { "name" => "INBOX", "messages" => 1 } ], read(connector, "list_mailboxes")["mailboxes"]
  ensure
    McpServer::Imap.ssl = saved if server
    server&.stop
  end

  test "calendar: list_calendars lists the calendars" do
    stub_google "#{CALENDAR}/users/me/calendarList", items: [ { id: "primary", summary: "Maya", primary: true, accessRole: "owner" } ]

    assert_equal [ "primary" ], read(google(:calendar), "list_calendars")["calendars"].pluck("calendar_id")
  end

  test "drive: search_files finds a file" do
    stub_google "#{DRIVE}/files", files: [ { id: "f1", name: "Party plan", mimeType: "application/vnd.google-apps.document" } ]

    assert_equal [ [ "f1", "Party plan" ] ], read(google(:drive), "search_files", query: "party")["files"].map { it.values_at("file_id", "name") }
  end

  test "clio: search_matters finds a matter" do
    stub_request(:get, "#{CLIO}/matters.json").with(query: hash_including({}), headers: { "Authorization" => "Bearer clio-token" })
      .to_return(headers: JSON_HEADERS, body: { data: [ { id: 11, display_number: "00011-Lease" } ], meta: { paging: {} } }.to_json)
    connector = connected_before_self_serve { @user.mcp_servers.create!(name: "clio", **McpServer.gallery_attributes(:clio), vault_entry: "Clio app",
      oauth_tokens: { "access_token" => "clio-token", "refresh_token" => "r", "expires_at" => 1.hour.from_now.to_i }) }

    assert_equal [ 11 ], read(connector, "search_matters", query: "lease")["matters"].pluck("id")
  end

  test "slack: search_messages finds a message" do
    stub_request(:post, "#{DurableAssistants::Slack::API}/search.messages")
      .with(body: hash_including("query" => "lease"), headers: { "Authorization" => "Bearer slack-token" })
      .to_return(headers: JSON_HEADERS, body: { ok: true, messages: { matches: [ { ts: "1.0", text: "The lease is signed", channel: { id: "C1", name: "office" } } ] } }.to_json)
    connector = connected_before_self_serve { @user.mcp_servers.create!(name: "slack_web", **McpServer.gallery_attributes(:slack_web),
      oauth_tokens: { "access_token" => "slack-token", "refresh_token" => "r", "expires_at" => 1.hour.from_now.to_i }) }

    assert_equal [ [ "office", "The lease is signed" ] ], read(connector, "search_messages", query: "lease")["messages"].map { it.values_at("channel_name", "text") }
  end

  test "deepwiki: read_wiki_structure answers about a repository" do
    stub_mcp_server(url: McpServer::SelfServe::DEEPWIKI, tools: [ mcp_tool("read_wiki_structure") ],
      calls: { "read_wiki_structure" => ->(arguments) { { content: [ { type: "text", text: "Topics of #{arguments["repoName"]}" } ] } } })
    connector = connected_before_self_serve { @user.mcp_servers.create!(name: "deepwiki", url: McpServer::SelfServe::DEEPWIKI) }
    assert connector.workspace.self_serve?

    result = connector.call_tool("read_wiki_structure", { "repoName" => "rails/rails" })
    assert_equal "Topics of rails/rails", result.dig("content", 0, "text")
  end

  private
    # A self-serve owner connects Gmail and Google Calendar only (McpServer::SelfServe::CONNECTS); one connected before keeps working.
    def connected_before_self_serve
      workspace = @user.personal_workspace
      workspace.update!(self_serve: false)
      connector = yield
      workspace.update!(self_serve: true)
      connector.reload
    end

    def google(kind)
      @user.mcp_servers.create!(name: kind.to_s, **McpServer.gallery_attributes(kind),
        oauth_tokens: { "access_token" => "#{kind}-token", "refresh_token" => "r", "expires_at" => 1.hour.from_now.to_i })
    end

    def stub_google(url, **body)
      stub_request(:get, url).with(query: hash_including({})).to_return(headers: JSON_HEADERS, body: body.to_json)
    end

    # The read as an assistant calls it: an error the model would read fails the eval.
    def read(connector, tool, **arguments)
      assert connector.workspace.self_serve?
      result = connector.call_tool(tool, arguments.stringify_keys)
      assert_not result["isError"], -> { "#{connector.name}'s #{tool} failed: #{result["content"]}" }
      result.fetch("structuredContent")
    end
end
