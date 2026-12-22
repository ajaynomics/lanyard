require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Agent::GmailInboxTest < ActiveSupport::TestCase
  include AgentTestHelper

  GMAIL = "https://gmail.googleapis.com/gmail/v1/users/me/profile"
  OWNER_EMAIL = "private-owner@example.com"
  MAILBOX = "confidential-mailbox@example.net"
  SECRET_TOKEN = "synthetic-gmail-access-token"

  setup do
    @owner = create_user(name: "Owner", email: OWNER_EMAIL)
    @workspace = Workspace.make(name: "Inbox workspace", owner: @owner)
    @agent = @workspace.agents.create!(user: @owner, name: "Desk", instructions: "Help.", model: Agent.models.first)
    @connector = @workspace.mcp_servers.create!(name: "gmail", user: @owner, url: "https://gmailmcp.googleapis.com/mcp/v1",
      oauth_scope: "https://www.googleapis.com/auth/gmail.readonly", oauth_tokens: { "access_token" => SECRET_TOKEN })
  end

  test "activate reports McpServer::SignInNeeded on unpersisted and persisted inbox with IDs only and fails closed" do
    stub_request(:get, GMAIL).to_return(status: 401, body: { error: { message: "unauthorized #{MAILBOX} #{SECRET_TOKEN}" } }.to_json)

    unpersisted = Agent::GmailInbox.new(agent: @agent)
    reports = capture_errors do
      assert_equal false, unpersisted.activate(connector: @connector, by: @owner, verified_email: OWNER_EMAIL, mailbox: MAILBOX)
    end
    assert_includes unpersisted.errors.full_messages, "Sign in to this Gmail connector before turning on its inbox."
    matches = reports.select { it[:error].is_a?(RuntimeError) && it[:error].message.include?("McpServer::SignInNeeded") }
    assert_equal 1, matches.size, "expected 1 RuntimeError report with class name, got #{reports.inspect}"
    entry = matches.sole
    assert_equal true, entry[:handled]
    assert_equal :warning, entry[:severity]
    assert_equal({ agent_id: @agent.id, mcp_server_id: @connector.id }, entry[:context].except(:rails))
    assert_report_clean(entry)

    persisted = @agent.create_gmail_inbox!(mcp_server: @connector, enabled_by: @owner, mailbox: MAILBOX, history_id: "100", enabled: true)
    persisted_reports = capture_errors do
      assert_equal false, persisted.activate(connector: @connector, by: @owner, verified_email: OWNER_EMAIL, mailbox: MAILBOX)
    end
    persisted_matches = persisted_reports.select { it[:error].is_a?(RuntimeError) && it[:error].message.include?("McpServer::SignInNeeded") }
    assert_equal 1, persisted_matches.size
    persisted_entry = persisted_matches.sole
    assert_equal({ agent_id: @agent.id, gmail_inbox_id: persisted.id, mcp_server_id: @connector.id }, persisted_entry[:context].except(:rails))
    assert_report_clean(persisted_entry)
  end

  test "activate reports DurableAssistants::Google::Error with IDs only and fails closed" do
    stub_request(:get, GMAIL).to_return(status: 503, body: { error: { message: "upstream down #{MAILBOX} #{OWNER_EMAIL}" } }.to_json)

    inbox = Agent::GmailInbox.new(agent: @agent)
    reports = capture_errors do
      assert_equal false, inbox.activate(connector: @connector, by: @owner, verified_email: OWNER_EMAIL, mailbox: MAILBOX)
    end
    assert_includes inbox.errors.full_messages, "Could not verify this Gmail connector. Try again."
    matches = reports.select { it[:error].is_a?(RuntimeError) && it[:error].message.include?("DurableAssistants::Google::Error") }
    assert_equal 1, matches.size, "expected 1 RuntimeError report with class name, got #{reports.inspect}"
    entry = matches.sole
    assert_equal true, entry[:handled]
    assert_equal :error, entry[:severity]
    assert_equal({ agent_id: @agent.id, mcp_server_id: @connector.id }, entry[:context].except(:rails))
    assert_report_clean(entry)
  end

  private
    def assert_report_clean(entry)
      haystack = "#{entry[:error].message}\n#{entry[:context].except(:rails).inspect}"
      [ MAILBOX, OWNER_EMAIL, SECRET_TOKEN ].each do |secret|
        assert_not_includes haystack, secret
      end
    end

    def capture_errors
      reported = []
      subscriber = Struct.new(:events) do
        def report(error, handled:, severity:, context:, source: nil)
          events << { error: error, handled: handled, severity: severity, context: context }
        end
      end.new(reported)
      Rails.error.subscribe(subscriber)
      yield
      reported
    ensure
      Rails.error.unsubscribe(subscriber) if subscriber
    end
end
