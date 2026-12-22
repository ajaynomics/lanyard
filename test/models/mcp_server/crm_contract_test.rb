require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/mcp_test_helper"

# The office's CRM (Twenty, config/install_connectors.yml) reached through the generic MCP client, with WebMock at
# the HTTP edge. Its requests keep McpContract and carry its key, and each way the server can fail reaches the
# model and the connector as a refusal that repeats nothing the server sent.
class McpServer::CrmContractTest < ActiveSupport::TestCase
  include AgentTestHelper
  include McpTestHelper
  include ActiveJob::TestHelper

  CRM = "http://example-crm:3000/mcp".freeze
  KEY = "made-up-crm-key".freeze
  # Both are Twenty's own tool names (test/lib/office/twenty_v2_56_1.txt).
  TOOLS = %w[ find_many_people create_one_person ].freeze
  SERVER_TEXT = "crm-internal-detail".freeze

  setup do
    @cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    @connectors = Rails.application.config.x.install_connectors
    Rails.application.config.x.install_connectors = { crm: @connectors.fetch(:crm).merge(url: CRM, api_key: KEY) }
    @owner_email, Rails.application.config.x.office[:owner_email] = Rails.application.config.x.office[:owner_email], "operator@example.com"
    @alice = create_user(name: "Alice", email: "operator@example.com")
    @conversation = create_conversation(@alice.agents.sole)
    stub_crm
    McpServer.turn_on(@alice.personal_workspace, "crm")
    perform_enqueued_jobs(only: McpServerRefreshJob)
    @crm = @alice.mcp_servers.find_by!(name: "crm")
  end

  teardown do
    Rails.cache = @cache
    Rails.application.config.x.install_connectors = @connectors
    Rails.application.config.x.office[:owner_email] = @owner_email
  end

  test "a call keeps the MCP contract from the handshake on, carries the CRM's key and names its tool and arguments" do
    assert_equal({ text: "created" }, create)

    assert_requested(:post, CRM, headers: { "Authorization" => "Bearer #{KEY}" }, times: 1) do |request|
      JSON.parse(request.body).values_at("method", "params") == [ "tools/call", { "name" => "create_one_person", "arguments" => {} } ]
    end
    assert_equal TOOLS, @crm.tools.pluck("name")
  end

  test "a request that leaves the contract is named, not answered" do
    message = { "jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => { "name" => "create_one_person" } }
    headers = { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream" }

    assert_equal [ "it does not name the protocol agreed", "its arguments are not an object" ], McpContract.breaches(message, headers)
  end

  { "a 400" => 400, "a 403 with no sign-in challenge" => 403, "a 404" => 404, "a 422" => 422, "a 500" => 500, "a 502" => 502 }.each do |name, status|
    test "#{name} is a refusal the connector shows, asking for no sign-in" do
      stub_crm { { status: status, body: SERVER_TEXT } }

      error = assert_raises(Tool::Refusal) { create }
      assert_match(/\ACould not reach crm: /, error.message)
      assert_equal [ error.message, false ], [ @crm.reload.refresh_error, @crm.sign_in_needed? ]
      assert_no_match(/#{SERVER_TEXT}/, error.message)
    end
  end

  test "five failed calls in a row rest the CRM, and the sixth never reaches it" do
    stub_crm { { status: 502 } }

    McpServer::Backoff::LIMIT.times { assert_raises(Tool::Refusal) { create } }
    error = assert_raises(Tool::Refusal) { create }

    assert_equal McpServer::Backoff.new(@crm).refusal, error.message
    assert_requested(:post, CRM, times: McpServer::Backoff::LIMIT) { JSON.parse(it.body)["method"] == "tools/call" }
  end

  test "a 429 says the CRM is rate-limited rather than failing inside, and counts toward its rest" do
    stub_crm { { status: 429, headers: { "Retry-After" => "30" } } }

    error = assert_raises(Tool::Refusal) { create }
    assert_equal "crm is rate-limited. Wait a couple minutes before trying it again.", error.message
    assert McpServer::Backoff.unavailable?(error.message)
    assert_equal error.message, @crm.reload.refresh_error
  end

  test "a call the CRM doesn't answer in time says it timed out and may still be working" do
    stub_crm { raise Net::ReadTimeout }

    error = assert_raises(Tool::Refusal) { create }
    assert_equal "crm timed out after #{McpServer::TIMEOUT}s (the server may still be working).", error.message
  end

  {
    "a body that is not JSON" => { headers: { "Content-Type" => "application/json" }, body: "<html>#{SERVER_TEXT}</html>" },
    "JSON that is not a JSON-RPC message" => { headers: { "Content-Type" => "application/json" }, body: [ SERVER_TEXT ].to_json },
    "a web page" => { headers: { "Content-Type" => "text/html" }, body: "<html>#{SERVER_TEXT}</html>" }
  }.each do |name, response|
    test "#{name} is a refusal that repeats nothing the CRM sent" do
      stub_crm { { status: 200, **response } }

      error = assert_raises(Tool::Refusal) { create }
      assert_match(/\A(Could not reach crm|crm sent)/, error.message)
      assert_no_match(/#{SERVER_TEXT}/, error.message)
      assert_no_match(/#{SERVER_TEXT}/, @crm.reload.refresh_error)
    end
  end

  test "an answer with no result says so" do
    stub_crm { |message| { status: 200, headers: { "Content-Type" => "application/json" }, body: { jsonrpc: "2.0", id: message["id"] }.to_json } }

    assert_equal "crm sent no result.", assert_raises(Tool::Refusal) { create }.message
  end

  test "the same call replayed creates the person once and returns what was recorded" do
    receive_create
    @conversation.invocations.sole.approve!(by: @alice)
    receive_create
    perform_enqueued_jobs(only: InvocationCallJob)

    done = { status: "done", result: { text: "created" }, isError: false }
    assert_equal done, receive_create
    assert_equal done, receive_create
    assert_requested(:post, CRM, times: 1) { JSON.parse(it.body)["method"] == "tools/call" }
  end

  private
    # The CRM keeps the contract, and answers tools/call with `failure`'s response when given one.
    def stub_crm(&failure)
      stub_request(:post, CRM).to_return do |request|
        message = McpContract.message!(request)
        next failure.call(message) if failure && message["method"] == "tools/call"

        McpContract.answer(message, tools: TOOLS.map { mcp_tool(it) }, call: ->(_) { { content: [ { type: "text", text: "created" } ] } })
      end
    end

    def create = @conversation.tool("mcp__crm__create_one_person").new(Invocation.new(conversation: @conversation)).call

    def receive_create
      payload = invocation_payload(@conversation, tool: "mcp__crm__create_one_person", arguments: {})
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: payload[:tool],
        arguments: {}, digest: payload[:digest]).deep_symbolize_keys
    end
end
