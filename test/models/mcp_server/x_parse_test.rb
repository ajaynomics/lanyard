require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class McpServer::XParseTest < ActiveSupport::TestCase
  include AgentTestHelper

  API = McpServer::X::URL
  KEYS = { "consumer_key" => "ck-4417", "consumer_secret" => "cs-9902", "access_token" => "at-3318", "access_secret" => "as-6620" }.freeze

  setup do
    @agent = create_user.agents.sole
    @connector = @agent.user.mcp_servers.create!(name: "x", url: API, token: McpServer::X.token(KEYS))
    @connector.refresh
  end

  test "a 200 response with invalid JSON fails refused and reports without leaking the body" do
    stub_request(:get, %r{\A#{API}/tweets/search/recent}).to_return(
      status: 200, headers: { "Content-Type" => "application/json" }, body: "{broken-canary-x-body")

    result = nil
    report = assert_error_reported(JSON::ParserError) do
      result = @connector.call_tool("search_recent", { "query" => "from:sam" })
    end

    assert result["isError"]
    assert_equal "X returned an unreadable response.", result.dig("content", 0, "text")
    assert report.handled
    assert_nil report.error.cause
    assert_not_includes report.error.message, "broken-canary-x-body"
  end

  test "a non-2xx HTML response refuses with the status without reporting invalid JSON" do
    stub_request(:get, %r{\A#{API}/tweets/search/recent}).to_return(
      status: 503, headers: { "Content-Type" => "text/html" }, body: "<html>down</html>")

    result = nil
    assert_no_error_reported do
      result = @connector.call_tool("search_recent", { "query" => "from:sam" })
    end

    assert result["isError"]
    assert_match "X answered 503", result.dig("content", 0, "text")
  end
end
