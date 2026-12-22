require "test_helper"

class McpServer::WikiAttachmentTest < ActiveSupport::TestCase
  test "described reports invalid JSON without leaking the body and returns nil" do
    result = nil

    report = assert_error_reported(JSON::ParserError) do
      result = McpServer::WikiAttachment.described("text" => "{broken-canary-wiki-att")
    end

    assert_nil result
    assert report.handled
    assert_nil report.error.cause
    assert_not_includes report.error.message, "broken-canary-wiki-att"
  end
end
