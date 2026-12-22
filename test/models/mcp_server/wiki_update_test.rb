require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class McpServer::WikiUpdateTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    x = Rails.application.config.x
    @entries = x.install_connectors
    x.install_connectors = { wiki: @entries.fetch(:wiki).merge(url: "https://wiki.example.test/mcp", compact_document_updates: true) }
    @user = create_user
    @server = @user.personal_workspace.mcp_servers.build(name: "wiki", install: "wiki")
  end

  teardown do
    Rails.application.config.x.install_connectors = @entries
  end

  test "receipt reports invalid JSON without leaking the body and falls back to unavailable" do
    payload = { "content" => [ { "type" => "text", "text" => "{broken-canary-wiki-upd" }, { "type" => "text", "text" => "ok" } ] }

    result = nil
    report = assert_error_reported(JSON::ParserError) do
      result = McpServer::WikiUpdate.receipt(@server, "update_document", "patch", payload)
    end

    assert_equal "unavailable", result["receipt"]
    assert report.handled
    assert_nil report.error.cause
    assert_not_includes report.error.message, "broken-canary-wiki-upd"
  end
end
