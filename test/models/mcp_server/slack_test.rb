require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# A Slack connector's tools (McpServer::Slack): each a Web API method called
# with the person's user token, its answer cut down to what the model needs.
# A message asks the person first, on a card that names where it goes, unless
# they let it send without asking. Opening a conversation sends nothing, so it
# asks nobody.
class McpServer::SlackTest < ActiveSupport::TestCase
  include AgentTestHelper

  API = "https://slack.com/api".freeze
  TOKEN, FRESH = "xoxp-test-5521", "xoxp-test-6402"
  READS = %w[ search_messages read_conversation list_conversations get_user ].freeze
  SENDS = {
    "send_message" => { "channel" => "C0123ABC4", "text" => "On it" },
    "schedule_message" => { "channel" => "C0123ABC4", "text" => "On it", "post_at" => "2026-12-01T09:00:00-05:00" }
  }.freeze
  OPEN = { "users" => [ "U0123ABC4" ] }.freeze

  setup do
    @agent = create_user.agents.sole
    @connector = @agent.user.mcp_servers.create!(name: "slack", **McpServer.gallery_attributes(:slack_web),
      oauth_tokens: { "access_token" => TOKEN, "refresh_token" => "xoxe-test-8830", "expires_at" => 1.hour.from_now.to_i })
    @calls, @waits = [], []
    waits, @wait = @waits, DurableAssistants::Slack.method(:wait)
    DurableAssistants::Slack.define_singleton_method(:wait) { |seconds| waits << seconds }
  end

  teardown do
    DurableAssistants::Slack.define_singleton_method(:wait, @wait)
    DurableAssistants::Slack.singleton_class.send(:private, :wait)
  end

  test "only the reads are marked read-only, and what others wrote is marked as data" do
    tools = McpServer::Slack::TOOLS.index_by { it["name"] }
    assert_equal [ *READS, *SENDS.keys, "open_conversation" ].sort, tools.keys.sort
    assert_equal READS.sort, tools.values.select { it.dig("annotations", "readOnlyHint") }.pluck("name").sort
    assert tools.values_at("search_messages", "read_conversation").all? { it["description"].include?(McpServer::Google::DATA) }
    words = tools.values.map { it["description"] }.join(" ")
    assert_no_match(/[’“”]/, words, "straight marks in what the model reads")
    assert_no_match(/\b(agent|AI|workflow|trial|app|tool|connector)s?\b/i, words)
  end

  test "a Slack connector lists these tools; reads and opening a conversation ask nobody, and a message shows its card, with Always offered" do
    answer_every_method
    make_core(@agent, @connector)
    @connector.refresh
    assert_equal McpServer::Slack::TOOLS.pluck("name"), @connector.reload.tools.pluck("name")
    tools = @agent.reload.conversation.tools.grep(Tool::Mcp).index_by { it.listing["name"] }
    assert_equal [ nil ], tools.values_at(*READS, "open_conversation").map(&:asks).uniq
    assert_equal [ :approval ], tools.values_at(*SENDS.keys).map(&:asks).uniq

    SENDS.each do |name, arguments|
      message = receive(name, arguments, "ask-#{name}")
      assert message.awaiting_person?, "#{name}: #{message.state} #{message.error}"
      assert_equal %w[ agent ], message.always_choices
    end
    assert_unasked receive("open_conversation", OPEN, "ask-open")
  end

  test "a message goes without asking where the person approves everything or said Always, and a message reaches other people" do
    answer_every_method
    with_setting(:app, :approvals, "others") do
      SENDS.each { |name, arguments| assert receive(name, arguments, "others-#{name}").awaiting_person?, "#{name} reaches other people" }
    end
    with_setting(:app, :approvals, "everything") do
      SENDS.each { |name, arguments| assert_unasked receive(name, arguments, "all-#{name}") }
    end
    SENDS.each do |name, arguments|
      @agent.permissions.create!(tool_name: "mcp__slack__#{name}", granted_by: @agent.user)
      assert_unasked receive(name, arguments, "always-#{name}")
    end
  end

  test "a Slack connector set to ask before every write asks for each one, opening a conversation too, with no Always" do
    answer_every_method
    @connector.update!(asks_every_write: true)
    with_setting(:app, :approvals, "everything") do
      { **SENDS, "open_conversation" => OPEN }.each do |name, arguments|
        write = receive(name, arguments, "every-#{name}")
        assert write.awaiting_person?, name
        assert_empty write.always_choices, name
      end
      assert_unasked receive("get_user", { "user" => "U0123ABC4" }, "every-read")
    end
  end

  test "an agent's permissions name Slack's messages among what reaches other people, and not opening a conversation" do
    make_core(@agent, @connector)
    @connector.refresh

    reaching = Agent::PermissionsSummary.new(@agent.reload).reaching
    assert_includes reaching, "send message (slack)"
    assert_includes reaching, "schedule message (slack)"
    assert_not_includes reaching, "open conversation (slack)"
  end

  test "a search keeps what it finds in channels, private channels, group messages and direct messages" do
    found = { "C1" => "office", "G1" => "partners", "G2" => "mpdm-maya--sam-1", "D1" => "U7" }
    slack "search.messages", messages: { paging: { page: 1, pages: 3 }, matches: found.each_with_index.map { |(id, name), index|
      { ts: "1.#{index}", user: "U1", username: "maya", text: "The lease is signed", channel: { id: id, name: name }, permalink: "https://office.example.test/#{id}" } } }

    content = call("search_messages", "query" => "lease")

    assert_equal [ "search.messages", { "query" => "lease", "count" => "20", "sort" => "timestamp" }, TOKEN ], @calls.sole
    assert_equal found.keys, content["messages"].pluck("channel")
    assert_equal({ "ts" => "1.0", "user" => "U1", "name" => "maya", "text" => "The lease is signed", "channel" => "C1", "channel_name" => "office",
      "link" => "https://office.example.test/C1" }, content["messages"].first)
    assert_equal [ 1, 3 ], content.values_at("page", "pages")
  end

  test "listing asks for every kind, unarchived, and says which kind each is and whether she is in it, with the next page's cursor" do
    slack "conversations.list", channels: [ { id: "C1", name: "office", is_member: true }, { id: "C2", name: "random", is_member: false },
      { id: "G1", name: "partners", is_private: true, is_member: true }, { id: "G2", name: "mpdm-a--b-1", is_mpim: true, is_private: true },
      { id: "D1", is_im: true, user: "U7" } ], response_metadata: { next_cursor: "dGVhbTpD" }

    content = call("list_conversations", "limit" => 500)

    assert_equal [ "conversations.list", { "types" => "public_channel,private_channel,mpim,im", "exclude_archived" => "true", "limit" => "200" }, TOKEN ], @calls.sole
    assert_equal [ "channel", "channel", "private channel", "group message", "direct message" ], content["conversations"].pluck("kind")
    assert_equal [ true, false ], content["conversations"].first(2).pluck("member")
    assert_equal "U7", content["conversations"].last["user"]
    assert_equal "dGVhbTpD", content["next_cursor"]
  end

  test "a direct message or a group message is opened by its people's ids" do
    slack "conversations.open", channel: { id: "G2" }

    assert_equal({ "channel" => "G2" }, call("open_conversation", "users" => %w[ U0123ABC4 U0456DEF7 ]))
    assert_equal [ "conversations.open", { "users" => "U0123ABC4,U0456DEF7" }, TOKEN ], @calls.sole
  end

  test "a conversation is read 15 messages at a time, a thread from its replies, and says when there is more" do
    slack "conversations.history", has_more: true, response_metadata: { next_cursor: "bmV4dA" },
      messages: [ { ts: "2.0", user: "U1", text: "Tile Thursday?", reply_count: 2, thread_ts: "2.0" } ]
    slack "conversations.replies", has_more: false, messages: [ { ts: "2.0", user: "U1", text: "Tile Thursday?" }, { ts: "2.1", bot_id: "B1", text: "Yes" } ]

    history = call("read_conversation", "channel" => "C1")
    thread = call("read_conversation", "channel" => "C1", "thread_ts" => "2.0", "limit" => 10)

    assert_equal [ [ "conversations.history", { "channel" => "C1", "limit" => "15" }, TOKEN ],
      [ "conversations.replies", { "channel" => "C1", "limit" => "10", "ts" => "2.0" }, TOKEN ] ], @calls
    assert_equal [ true, "bmV4dA", 2 ], [ *history.values_at("more_available", "next_cursor"), history["messages"].sole["replies"] ]
    assert_not thread.key?("more_available")
    assert_equal "B1", thread["messages"].last["user"]
  end

  test "a read Slack holds back for longer than a call should take answers at once, saying how long, and waits for nothing" do
    slack "conversations.history", status: 429, headers: { "Retry-After" => "58" }

    content = call("read_conversation", "channel" => "C1")

    assert_equal [ true, 58 ], content.values_at("rate_limited", "retry_after_seconds")
    assert_match "search_messages", content["guidance"]
    assert_empty @waits
    assert_equal 1, @calls.size
  end

  test "a post Slack holds back is a failure that says nothing was done, never an answer that reads as posted" do
    slack "chat.postMessage", status: 429, headers: { "Retry-After" => "58" }

    assert_match(/nothing was done.*58 seconds/i, tool_error("send_message", "channel" => "C1", "text" => "Hi"))
    assert_empty @waits
  end

  test "a post Slack never answered, or failed on, may have gone out, and says to look first; a read or an unsent post does not" do
    post = stub_request(:post, "#{API}/chat.postMessage")
    post.to_raise(Net::ReadTimeout)
    assert_match "may have gone through", tool_error("send_message", "channel" => "C1", "text" => "Hi")
    post.to_return(status: 503)
    assert_match "may have gone through", tool_error("send_message", "channel" => "C1", "text" => "Hi")
    post.to_raise(Errno::ECONNREFUSED)
    assert_no_match "may have gone through", tool_error("send_message", "channel" => "C1", "text" => "Hi")
    stub_request(:post, "#{API}/users.info").to_raise(Net::ReadTimeout)
    assert_no_match "may have gone through", tool_error("get_user", "user" => "U1")
  end

  test "a person is looked up by id" do
    slack "users.info", user: { id: "U1", name: "maya", real_name: "Maya Lin", tz: "America/Toronto", is_bot: false,
      profile: { display_name: "maya", title: "Office manager" } }

    assert_equal({ "id" => "U1", "name" => "Maya Lin", "display_name" => "maya", "title" => "Office manager", "time_zone" => "America/Toronto", "bot" => false },
      call("get_user", "user" => "U1")["user"])
    assert_equal [ "users.info", { "user" => "U1" }, TOKEN ], @calls.sole
  end

  test "a message is posted as her, in a thread when one is named, and one is scheduled for a Unix time" do
    slack "chat.postMessage", channel: "C1", ts: "3.0"
    slack "chat.scheduleMessage", channel: "C1", scheduled_message_id: "Q1", post_at: 1_796_000_000

    assert_equal({ "channel" => "C1", "ts" => "3.0" }, call("send_message", "channel" => "C1", "text" => "On it", "thread_ts" => "2.0"))
    scheduled = call("schedule_message", "channel" => "C1", "text" => "Reminder", "post_at" => "2026-12-01T09:00:00-05:00")

    assert_equal [ "chat.postMessage", { "channel" => "C1", "text" => "On it", "thread_ts" => "2.0" }, TOKEN ], @calls.first
    assert_equal [ "chat.scheduleMessage", { "channel" => "C1", "text" => "Reminder", "post_at" => Time.utc(2026, 12, 1, 14).to_i.to_s }, TOKEN ], @calls.last
    assert_equal "Q1", scheduled["scheduled_message_id"]
  end

  test "a time that is not one, or names no zone, says so without calling Slack" do
    [ "Friday", "2026-12-01T09:00:00", "2026-12-01" ].each do |time|
      assert_match "post_at must be an ISO 8601 time", tool_error("schedule_message", "channel" => "C1", "text" => "Hi", "post_at" => time)
    end
    assert_empty @calls
  end

  test "Slack's refusal is an error the model reads" do
    slack "conversations.history", ok: false, error: "channel_not_found"

    assert_equal "Slack refused conversations.history: channel_not_found", tool_error("read_conversation", "channel" => "C9")
  end

  test "a post's card names the conversation, from Slack and not from the agent, with every word and the time it goes" do
    slack "conversations.info", given: { "channel" => "C0123ABC4" }, channel: { id: "C0123ABC4", name: "office" }
    slack "conversations.info", given: { "channel" => "D0123ABC4" }, channel: { id: "D0123ABC4", is_im: true, user: "U0123ABC4" }
    slack "conversations.info", given: { "channel" => "G0123ABC4" }, channel: { id: "G0123ABC4", is_mpim: true, name: "mpdm-maya--sam-1" }
    slack "users.info", given: { "user" => "U0123ABC4" }, user: { id: "U0123ABC4", real_name: "Maya Lin" }
    slack "users.info", given: { "user" => "U0456DEF7" }, user: { id: "U0456DEF7", name: "sam" }
    @agent.update!(time_zone: "Eastern Time (US & Canada)")

    assert_equal({ "To" => "#office", "Text" => "On it" }, card("send_message", "channel" => "C0123ABC4", "text" => "On it"))
    assert_equal({ "To" => "Maya Lin (direct message)", "Text" => "On it", "In a thread" => "Yes" },
      card("send_message", "channel" => "D0123ABC4", "text" => "On it", "thread_ts" => "2.0"))
    assert_equal({ "To" => "Group message with maya, sam", "Text" => "On it", "Goes at" => "Tue 1 Dec 2026 at 9:00 AM" },
      card("schedule_message", "channel" => "G0123ABC4", "text" => "On it", "post_at" => "2026-12-01T14:00:00Z"))
    @connector.update!(asks_every_write: true)
    assert_equal({ "With" => "Maya Lin, sam" }, card("open_conversation", "users" => %w[ U0123ABC4 U0456DEF7 ]))
  end

  test "a card whose names Slack won't give shows the id and every word, and can still be allowed" do
    slack "conversations.info", ok: false, error: "missing_scope"

    assert_error_reported(DurableAssistants::Slack::Error) do
      assert_equal({ "To" => "C0123ABC4", "Text" => "On it" }, card("send_message", "channel" => "C0123ABC4", "text" => "On it"))
    end
    @connector.update!(oauth_tokens: { "access_token" => TOKEN, "expires_at" => 1.minute.ago.to_i })
    assert_equal({ "To" => "C0123ABC4", "Text" => "On it" }, card("send_message", "channel" => "C0123ABC4", "text" => "On it"))
  end

  test "a token Slack turns away is renewed once and the call made with the new one" do
    stub_request(:post, "#{API}/users.info").with(headers: { "Authorization" => "Bearer #{TOKEN}" }).to_return(body: { ok: false, error: "token_expired" }.to_json)
    stub_request(:post, "#{API}/users.info").with(headers: { "Authorization" => "Bearer #{FRESH}" }).to_return(body: { ok: true, user: { id: "U1" } }.to_json)
    renewed = stub_request(:post, "#{API}/oauth.v2.access").with(body: hash_including("refresh_token" => "xoxe-test-8830"))
      .to_return(body: { ok: true, access_token: FRESH, refresh_token: "xoxe-test-9941", token_type: "user", expires_in: 43_200 }.to_json)

    with_slack_app { assert_equal "U1", call("get_user", "user" => "U1")["user"]["id"] }
    assert_requested renewed, times: 1
  end

  test "a token Slack turns away with nothing to renew it asks for a new sign-in" do
    @connector.update!(oauth_tokens: { "access_token" => TOKEN })
    slack "users.info", ok: false, error: "token_revoked"

    assert_raises(McpServer::SignInNeeded) { McpServer::Slack.new(@connector).call_tool("get_user", { "user" => "U1" }) }
  end

  private
    def assert_unasked(call) = assert(call.running? || call.succeeded?, "#{call.tool_name}: #{call.state} #{call.error}")

    # For what a call that asks nobody may go on to do.
    def answer_every_method = stub_request(:post, %r{\A#{API}/}).to_return(body: { ok: true, channel: { id: "D0123ABC4" } }.to_json)

    # Slack's answer to one method, each call to it kept: the method, its form and its token.
    def slack(method, status: 200, headers: {}, given: {}, **answer)
      stub_request(:post, "#{API}/#{method}").with(body: hash_including(given)).to_return do |request|
        @calls << [ method, URI.decode_www_form(request.body.to_s).to_h, request.headers["Authorization"].delete_prefix("Bearer ") ]
        { status: status, headers: headers, body: { ok: true, **answer }.to_json }
      end
    end

    def receive(name, arguments, call_id)
      make_core(@agent, @connector) unless @agent.core?(@connector)
      conversation, tool = @agent.reload.conversation, "mcp__slack__#{name}"
      payload = invocation_payload(conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
      conversation.invocations.find_by!(call_id: call_id)
    end

    # What the card shows once its names are looked up, by the job that does it.
    def card(name, arguments)
      invocation = receive(name, arguments, "card#{SecureRandom.hex(3)}")
      assert_equal arguments, invocation.details, "until then, the call as it was made"
      invocation.fetch_preview
      assert invocation.approvable?
      invocation.details
    end

    def call(name, arguments)
      result = McpServer::Slack.new(@connector).call_tool(name, arguments)
      assert_nil result["isError"], result.dig("content", 0, "text")
      result["structuredContent"]
    end

    def tool_error(name, arguments)
      result = McpServer::Slack.new(@connector).call_tool(name, arguments)
      assert result["isError"]
      result.dig("content", 0, "text")
    end

    def with_slack_app
      x = Rails.application.config.x
      saved, x.connectors = x.connectors, x.connectors.to_h.deep_merge(apps: { slack: { client_id: "slack-client", client_secret: "slack-secret" } })
      yield
    ensure
      x.connectors = saved
    end
end
