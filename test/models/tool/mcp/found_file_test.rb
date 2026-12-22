require "test_helper"
require_relative "../../../test_helpers/agent_test_helper"
require_relative "../../../test_helpers/mcp_test_helper"

class Tool::Mcp::FoundFileTest < ActiveSupport::TestCase
  include AgentTestHelper
  include McpTestHelper

  setup do
    @agent = create_user.agents.sole
    @server = create_mcp_server(@agent, tools: [ mcp_tool("read") ])
    @invocation = Invocation.new(conversation: create_conversation(@agent))
  end

  test "invalid base64 in an embedded resource reports ArgumentError without leaking the blob" do
    payload = { "content" => [ { "type" => "resource", "resource" => { "uri" => "file:///note.txt", "mimeType" => "text/plain", "blob" => "!!!canary-blob-text!!!" } } ] }

    result = nil
    report = assert_error_reported(ArgumentError) do
      result = Tool::Mcp::FoundFile.new(@invocation, @server).describe(payload)
    end

    assert_match(/bytes couldn't be read/, result["note"])
    assert report.handled
    assert_nil report.error.cause
    assert_not_includes report.error.message, "canary-blob-text"
  end

  test "an ArgumentError raised while holding a decoded file propagates instead of being swallowed" do
    @agent.define_singleton_method(:saves_files?) { true }
    @invocation.define_singleton_method(:hold_file) { |**| raise ArgumentError, "bad hold_file args" }
    payload = { "content" => [ { "type" => "resource", "resource" => { "uri" => "file:///note.txt", "mimeType" => "text/plain", "blob" => Base64.strict_encode64("hello") } } ] }

    error = assert_raises(ArgumentError) do
      Tool::Mcp::FoundFile.new(@invocation, @server).describe(payload)
    end

    assert_equal "bad hold_file args", error.message
  end
end
