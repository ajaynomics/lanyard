require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class McpServer::GmailConcurrentRenewalTest < ActiveSupport::TestCase
  include AgentTestHelper
  self.use_transactional_tests = false

  TOKEN = "https://oauth2.googleapis.com/token".freeze
  REVOKE = "https://oauth2.googleapis.com/revoke".freeze
  MAILBOX = %r{\Ahttps://gmail\.googleapis\.com/gmail/v1/users/me/}
  CALENDAR = "https://www.googleapis.com/calendar/v3/users/me/calendarList".freeze
  # How long a check waits for another thread to get somewhere. Generous, because
  # a busy CI host can take seconds to schedule a thread; a passing run never waits it out.
  WAIT = 15

  setup do
    @owner = create_user(name: "Gmail Renewal", email: "gmail-renewal@example.test")
    @workspace = @owner.personal_workspace
    @conversation = @owner.agents.sole.conversation
    @connector = @conversation.mcp_servers.create!(name: "synthetic_gmail", user: @owner,
      url: "https://gmailmcp.googleapis.com/mcp", oauth_client: { "client_id" => "fictional-client" },
      oauth_tokens: { "access_token" => "fictional-expired", "refresh_token" => "fictional-refresh", "expires_at" => 1.minute.ago.to_i },
      gmail_grant: { "workspace_id" => @workspace.id, "conversation_id" => @conversation.id, "agent_id" => @conversation.agent_id,
        "granted_at" => Time.current.iso8601, "email" => "mailbox@example.test" })

    @entered, @release = Queue.new, Queue.new
    @token_response = { body: { access_token: "fictional-fresh", expires_in: 3600, token_type: "Bearer" }.to_json }
    @refresh = stub_request(:post, TOKEN).with(body: hash_including("grant_type" => "refresh_token", "refresh_token" => "fictional-refresh"))
      .to_return do
        @entered << true
        @release.pop(timeout: WAIT * 4)
        raise "test did not release the token response" unless @release.closed?
        @token_response
      end
    @mailbox = stub_request(:get, %r{#{MAILBOX}threads\?}).with(headers: { "Authorization" => "Bearer fictional-fresh" })
      .to_return(body: { threads: [] }.to_json)
    stub_request(:post, REVOKE).to_return(status: 200)
  end

  teardown do
    stub_request(:post, REVOKE).to_return(status: 200)
    @workspace&.mcp_servers&.destroy_all
    @owner&.made_agents&.destroy_all
    @workspace&.destroy!
    @owner&.destroy!
  end

  test "three concurrent Gmail searches use one renewal for the same expired grant" do
    results = concurrent_searches

    observed = {
      refreshes: WebMock::RequestRegistry.instance.times_executed(@refresh.request_pattern),
      mailbox_reads: WebMock::RequestRegistry.instance.times_executed(@mailbox.request_pattern),
      results: results.map { |result| result.dig("content", 0, "text") }
    }
    assert_equal({ refreshes: 1, mailbox_reads: 3, results: [ { threads: [] }.to_json ] * 3 }, observed)
  end

  test "revocation while the token response is blocked denies every search before Gmail reads" do
    results = concurrent_searches do |_, waiters|
      await_waiters(waiters)
      @connector.reload.revoke_gmail_grant!(by: @owner)
    end

    assert_equal [ true ] * 3, results.map { |result| result["isError"] }
    assert_not_requested :any, MAILBOX
    assert_nil @connector.reload.oauth_tokens
    assert_not @connector.enabled?
  end

  test "ordinary Calendar reads share the same renewal path" do
    server = calendar_connector
    request = stub_request(:get, CALENDAR).with(headers: { "Authorization" => "Bearer fictional-fresh" })
      .to_return(body: { items: [] }.to_json)

    results = concurrent_searches(server:, tool: "list_calendars", arguments: {})

    assert_equal [ { "calendars" => [] } ] * 3, results.map { it["structuredContent"] }
    assert_requested @refresh, times: 1
    assert_requested request, times: 3
  end

  test "a replacement Gmail grant is not used by any call waiting on the old one" do
    grant = @connector.gmail_grant.merge("start_id" => 1)
    @connector.update!(gmail_grant: grant)
    replacement = @connector.oauth_tokens.merge("access_token" => "replacement-access", "expires_at" => 1.hour.from_now.to_i)

    results = concurrent_searches do |_, waiters|
      await_waiters(waiters)
      @connector.reload.update!(gmail_grant: grant.merge("start_id" => 2), oauth_tokens: replacement)
    end

    assert_equal [ true ] * 3, results.map { it["isError"] }
    assert_not_requested :any, MAILBOX
    assert_requested @refresh, times: 1
    assert @connector.reload.oauth_tokens == replacement, "the old refresh cannot overwrite the replacement"
    assert_equal 2, @connector.gmail_grant["start_id"]
  end

  test "turning off search for the agent refuses every waiting read" do
    results = concurrent_searches do |_, waiters|
      await_waiters(waiters)
      @conversation.agent.update!(disabled_tools: [ "mcp__synthetic_gmail__search_threads" ])
    end

    assert_equal [ true ] * 3, results.map { it["isError"] }
    assert_not_requested :any, MAILBOX
    assert_requested @refresh, times: 1
  end

  test "ordinary replacement sign-in at the same time with the same tokens cannot be adopted" do
    server = calendar_connector
    tokens = { "access_token" => "fictional-expired", "refresh_token" => "fictional-refresh", "expires_in" => -60 }
    travel_to Time.current do
      McpServer::Authorization.new(server).save_tokens(tokens)
      original = server.reload.oauth_tokens
      replacement = nil
      results = concurrent_searches(server:, tool: "list_calendars", arguments: {}) do |_, waiters|
        await_waiters(waiters)
        McpServer::Authorization.new(server.reload).save_tokens(tokens)
        replacement = server.reload.oauth_tokens
      end

      assert original.except("_google_sign_in") == replacement.except("_google_sign_in"), "only the sign-in identity changed"
      assert_not_equal original["_google_sign_in"], replacement["_google_sign_in"]
      assert_equal [ true ] * 3, results.map { it["isError"] }
      assert_not_requested :any, CALENDAR
      assert_requested @refresh, times: 1
      assert server.reload.oauth_tokens == replacement, "the old refresh cannot overwrite the replacement"
    end
  end

  test "ordinary sign-out while waiting does not restore tokens" do
    server = calendar_connector
    results = concurrent_searches(server:, tool: "list_calendars", arguments: {}) do |_, waiters|
      await_waiters(waiters)
      server.reload.sign_out
    end

    assert_equal [ true ] * 3, results.map { it["isError"] }
    assert_not_requested :any, CALENDAR
    assert_nil server.reload.oauth_tokens
  end

  test "waiters leave by their deadline without a second refresh or mailbox read" do
    leader, *followers = concurrent_searches do |calls, waiters|
      await_waiters(waiters)
      calls.drop(1).each do |call|
        assert call.join(WAIT), "the waiter did not leave while the response was still held"
      end
      assert_not_requested :any, MAILBOX
    end

    assert_equal({ "threads" => [] }, leader["structuredContent"])
    assert_equal [ true ] * 2, followers.map { it["isError"] }
    assert_requested @refresh, times: 1
    assert_requested @mailbox, times: 1
  end

  test "an ambiguous provider response does not start another renewal or permit a read" do
    @token_response = { status: 502, body: { error: "fictional-private" }.to_json }
    results = concurrent_searches { |_, waiters| await_waiters(waiters) }
    results << search(@connector.id, "search_threads", { query: "fictional" }).value

    assert_equal [ true ] * 4, results.map { it["isError"] }
    assert results.none? { it.to_json.include?("fictional-private") }
    assert_not_requested :any, MAILBOX
    assert_requested @refresh, times: 1
  end

  test "one caller reclaims a failed Gmail renewal after the cool-off" do
    success = @token_response
    @token_response = { status: 502, body: { error: "fictional-private" }.to_json }
    @release.close
    assert search(@connector.id, "search_threads", { query: "fictional" }).value["isError"]
    assert @entered.pop(timeout: WAIT)
    assert_requested @refresh, times: 1
    assert_not_requested :any, MAILBOX

    @release = Queue.new
    @token_response = success
    results = travel(6.minutes) { concurrent_searches }
    assert_equal [ { "threads" => [] } ] * 3, results.map { it["structuredContent"] }
    assert_requested @refresh, times: 2
    assert_requested @mailbox, times: 3
  end

  test "ordinary Calendar waiting reads stop when the agent turns off the tool" do
    server = calendar_connector
    provider = stub_request(:get, CALENDAR).to_return(body: { items: [] }.to_json)
    results = concurrent_searches(server:, tool: "list_calendars", arguments: {}) do |_, waiters|
      await_waiters(waiters)
      @conversation.agent.update!(disabled_tools: [ "mcp__synthetic_calendar__list_calendars" ])
    end

    assert_requested @refresh, times: 1
    assert_not_requested provider
    assert_equal [ true ] * 3, results.map { it["isError"] }
  end

  test "ordinary Calendar waiting reads stop when the workspace turns off the tool" do
    server = calendar_connector
    provider = stub_request(:get, CALENDAR).to_return(body: { items: [] }.to_json)
    results = concurrent_searches(server:, tool: "list_calendars", arguments: {}) do |_, waiters|
      await_waiters(waiters)
      @workspace.update!(disabled_tools: [ "mcp__synthetic_calendar__list_calendars" ])
    end

    assert_requested @refresh, times: 1
    assert_not_requested provider
    assert_equal [ true ] * 3, results.map { it["isError"] }
  end

  test "enabled inbox pollers waiting on renewal do not read Gmail after opt-out" do
    inbox, profile = gmail_inbox
    concurrent_renewals(-> { poll(inbox) }) do |_, waiters|
      await_waiters(waiters)
      inbox.reload.pause!
    end

    assert_requested @refresh, times: 1
    assert_not_requested profile
    assert_not_requested :any, MAILBOX
    assert_not inbox.reload.enabled?
  end

  test "enabled inbox pollers waiting on renewal do not read Gmail after owner removal" do
    inbox, profile = gmail_inbox
    concurrent_renewals(-> { poll(inbox) }) do |_, waiters|
      await_waiters(waiters)
      @workspace.memberships.owner.sole.destroy!
    end

    assert_requested @refresh, times: 1
    assert_not_requested profile
    assert_not_requested :any, MAILBOX
    assert_not inbox.reload.enabled?
  end

  test "a lost forced renewal response fences even an unexpired access token" do
    server, old_token = unexpired_calendar
    @token_response = { status: 502, body: { error: "fictional-private" }.to_json }
    @release.close

    assert calendar_read(server).value["isError"]
    assert calendar_read(server).value["isError"]

    assert_requested old_token, times: 1
    assert_requested @refresh, times: 1
    assert server.reload.oauth_tokens["expires_at"] > Time.current.to_i
    assert_nil server.refresh_claimed_at
  end

  test "an aged exact forced renewal claim is not taken over and its old token is not sent" do
    server, old_token = unexpired_calendar
    leader = calendar_read(server)
    assert @entered.pop(timeout: WAIT), "the original 401 did not start renewal"
    server.reload.update!(refresh_claimed_at: 6.minutes.ago)
    assert server.refresh_claim.present?
    follower = calendar_read(server)
    assert follower.value["isError"]

    assert_requested old_token, times: 1
    assert_requested @refresh, times: 1
  ensure
    @release.close
    leader&.join
  end

  private
    def await_waiters(waiters)
      2.times { assert waiters.pop(timeout: WAIT), "a caller did not wait on the live claim" }
    end

    def calendar_connector
      @workspace.mcp_servers.create!(name: "synthetic_calendar", user: @owner,
        url: "https://calendarmcp.googleapis.com/mcp", oauth_client: @connector.oauth_client, oauth_tokens: @connector.oauth_tokens)
    end

    def concurrent_searches(server: @connector, tool: "search_threads", arguments: { query: "fictional" }, &during_renewal)
      concurrent_renewals(-> { search(server.id, tool, arguments) }, &during_renewal)
    end

    def concurrent_renewals(call)
      renewing, waiters = Queue.new, Queue.new
      trace = TracePoint.new(:call) do |event|
        renewing << true if event.defined_class == McpServer::Google && event.method_id == :renew
        waiters << true if event.defined_class.name == "McpServer::Google::Renewal" && event.method_id == :wait_for_renewal
      end
      calls = []
      trace.enable(target_thread: nil) do
        calls << call.call
        assert @entered.pop(timeout: WAIT), "the first search did not reach the token endpoint"
        2.times { calls << call.call }
        3.times { assert renewing.pop(timeout: WAIT), "a search did not reach renewal" }
        yield calls, waiters if block_given?
      end
      @release.close
      calls.map(&:value)
    ensure
      @release.close
      calls.each(&:join)
    end

    def calendar_read(server) = search(server.id, "list_calendars", {})

    def unexpired_calendar
      server = calendar_connector
      server.update!(oauth_tokens: server.oauth_tokens.merge("expires_at" => 1.hour.from_now.to_i))
      old_token = stub_request(:get, CALENDAR).with(headers: { "Authorization" => "Bearer fictional-expired" }).to_return(status: 401)
      stub_request(:get, CALENDAR).with(headers: { "Authorization" => "Bearer fictional-fresh" }).to_return(body: { items: [] }.to_json)
      [ server, old_token ]
    end

    def gmail_inbox
      connector = @workspace.mcp_servers.create!(name: "ordinary_gmail", user: @owner, url: @connector.url,
        oauth_client: @connector.oauth_client, oauth_tokens: @connector.oauth_tokens)
      inbox = @conversation.agent.create_gmail_inbox!(mcp_server: connector, enabled_by: @owner, enabled: true, mailbox: "mailbox@example.test")
      profile = stub_request(:get, %r{#{MAILBOX}profile\z}).to_return(body: { emailAddress: inbox.mailbox, historyId: "10" }.to_json)
      [ inbox, profile ]
    end

    def poll(inbox)
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { @workspace.gmail_inboxes.find(inbox.id).fetch }
      end
    end

    def search(server_id, tool, arguments)
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          connector = @workspace.mcp_servers.find(server_id)
          conversation = @workspace.conversations.find(@conversation.id)
          connector.call_tool(tool, arguments, conversation: conversation)
        end
      end
    end
end
