require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/mcp_test_helper"

# A server that is down or rate-limited is left alone for a while (McpServer::Backoff), so an agent doesn't call it
# again and again: once, an agent called a rate-limited one 1,410 times in an hour.
class McpServer::BackoffTest < ActiveSupport::TestCase
  include AgentTestHelper
  include McpTestHelper

  REST = "wiki is temporarily unavailable or rate-limited. Wait a couple minutes before trying it again, and move on to other work or tell the person.".freeze

  setup do
    @cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    @agent = create_user.agents.sole
    @server = create_mcp_server(@agent, tools: [ mcp_tool("search") ])
    @invocation = Invocation.new(conversation: create_conversation(@agent))
    @calls = 0
  end
  teardown { Rails.cache = @cache }

  test "five rate-limited answers in a row and the sixth call is refused without reaching the server, until the cooldown ends" do
    answer_with "Rate limited: too many requests"
    McpServer::Backoff::LIMIT.times { assert_equal "mcp__wiki__search failed: Rate limited: too many requests", refused.message }
    assert_equal 5, @calls

    assert_equal REST, refused.message
    assert_equal 5, @calls, "not called"

    travel McpServer::Backoff::COOLDOWN + 1.second
    answer_with nil
    assert_equal({ text: "found" }, search)
    assert_equal 6, @calls, "called again after the cooldown"
  end

  # Solid Cache's increment, like MemoryStore's, keeps the count's first expiry: a server still failing when that
  # window ends would otherwise start again at one and be called four more times.
  test "a server that keeps failing keeps resting, past the window its count began in" do
    answer_with "HTTP 503"
    McpServer::Backoff::LIMIT.times { refused }
    assert_operator McpServer::Backoff::COOLDOWN * 3, :>, McpServer::Backoff::WINDOW

    3.times do |rest|
      travel McpServer::Backoff::COOLDOWN + 1.second
      assert_equal "mcp__wiki__search failed: HTTP 503", refused.message, "one try after rest #{rest + 1}"
      assert_equal REST, refused.message, "rests again after rest #{rest + 1}"
    end
    assert_equal 8, @calls
  end

  test "an unreachable server is left alone after five failures; a sign-in is not one of them" do
    stub_request(:post, MCP_URL).to_return(status: 401)
    6.times { assert_match(/sign in again/, refused.message) }

    stub_request(:post, MCP_URL).to_return(status: 503)
    5.times { assert_match(/Could not reach wiki/, refused.message) }
    WebMock::RequestRegistry.instance.reset!
    assert_equal REST, refused.message
    assert_not_requested :post, MCP_URL
  end

  test "a tool's own error, however often, is the model's to read, not a reason to rest" do
    answer_with "Issue ABC-502 not found"
    7.times { assert_equal "mcp__wiki__search failed: Issue ABC-502 not found", refused.message }
    assert_equal 7, @calls
  end

  test "an answer that works starts the count again" do
    answer_with "HTTP 429"
    4.times { refused }
    answer_with nil
    search
    answer_with "HTTP 429"
    4.times { refused }
    assert_equal "mcp__wiki__search failed: HTTP 429", refused.message, "the fifth since the answer that worked"
    assert_equal REST, refused.message
    assert_equal 10, @calls
  end

  test "servers rest apart" do
    other = create_mcp_server(@agent, name: "notes", url: "https://notes.example.test/mcp", tools: [ mcp_tool("jot") ])
    McpServer::Backoff::LIMIT.times { McpServer::Backoff.new(@server).failed }

    assert McpServer::Backoff.new(@server).open?
    assert_not McpServer::Backoff.new(other).open?
  end

  private
    def answer_with(error)
      stub_mcp_server(calls: { "search" => ->(_) {
        @calls += 1
        error ? { content: [ { type: "text", text: error } ], isError: true } : { content: [ { type: "text", text: "found" } ] }
      } })
    end

    def search = @agent.conversation.tool("mcp__wiki__search").new(@invocation).call
    def refused = assert_raises(Tool::Refusal) { search }
end
