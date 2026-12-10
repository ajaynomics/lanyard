require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# The two guards on the owner's own ask (Workspace::ApprovalPolicy#allows?,
# Tool#owners_ask?): it lets a call run unasked only in a self-serve
# workspace, and never a call that asks every time. In each test the owner
# did ask, so it is the guard alone that keeps the card. Names and numbers
# are made up.
class Workspace::ApprovalPolicyTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  HER_CELL = "5555550100".freeze
  SAM = "5555550123".freeze

  setup do
    install_sidecar_settings
    install_voipms_settings
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions}).to_return(status: 202, body: { id: 1, status: "placed" }.to_json)
    @owner = create_user(name: "Mara")
    @agent = @owner.agents.sole
    @agent.update!(phone_number: "5555550101")
    @conversation = create_conversation(@agent)
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  # g-selfserve: outside self-serve her own ask is no approval. Her text from
  # her confirmed phone is the one ask an ordinary workspace knows as hers.
  test "outside a self-serve workspace, the owner's own ask still asks under the install's ask" do
    ApprovalPhone.create!(user: @owner, agent: @agent, number: HER_CELL, confirmed_at: Time.current)
    @conversation.receive("Text Sam the library hours", from: "Mara", via: "Text", request_id: "text:1",
      answer_back: { "via" => "Text", "read_back" => true, "to" => HER_CELL })
    invocation = receive_send_text
    text = invocation.tool_class.new(invocation)
    assert text.owners_ask?, "her own text from her confirmed phone started the run"
    assert_not @agent.workspace.self_serve?

    policy = @agent.workspace.approvals
    assert_equal "ask", policy.name
    assert_not policy.allows?(text), "her ask counts only in a self-serve workspace"
    assert invocation.awaiting_person?, "her assistant's text to Sam waits for her"
  end

  test "in a self-serve workspace, the owner's own ask lets nothing through that asks every time" do
    @agent.workspace.update!(self_serve: true)
    @agent.update!(asks_every_text: true)
    @conversation.submit("Text Sam the library hours", request_id: "app-1", author: @owner, typed: true)
    text = send_text
    assert text.owners_ask?, "her own words in the app started the run"
    assert text.every_time?, "her Ask before every text message is on"

    assert_not @agent.workspace.approvals.allows?(text), "a call that asks every time still asks, though she asked"
  end

  # g-everytime: her Google Calendar, which she may connect in a self-serve
  # workspace, asks every time when she set it to ask before every write, and
  # when an event would email its guests. Asked for in her own words, either
  # still waits for her.
  test "in a self-serve workspace, the owner's own ask for a call that asks every time still waits for her" do
    @agent.workspace.update!(self_serve: true)
    calendar = @agent.workspace.mcp_servers.create!(McpServer.gallery_attributes(:calendar).merge(name: "calendar", user: @owner,
      token: "made-up-token", vault_entry: "Made-up OAuth app", refreshed_at: Time.current,
      tools: [ { "name" => "create_event", "annotations" => { "readOnlyHint" => false }, "input_schema" => { "type" => "object" } } ]))
    @conversation.submit("Put lunch with Sam on my calendar", request_id: "app-1", author: @owner, typed: true)

    calendar.update!(asks_every_write: true)
    assert_waits_for_her "set to ask before every write",
      create_event("c1", "summary" => "Lunch with Sam", "start" => "2027-03-11T12:00", "end" => "2027-03-11T13:00")

    calendar.update!(asks_every_write: false)
    assert_waits_for_her "emailing its guests",
      create_event("c2", "summary" => "Lunch with Sam", "start" => "2027-03-11T12:00", "end" => "2027-03-11T13:00",
        "attendees" => [ "sam@example.org" ], "send_updates" => "all")
  end

  private
    def assert_waits_for_her(why, invocation)
      tool = invocation.tool_class.new(invocation)
      assert tool.owners_ask?, "her own words in the app started the run (#{why})"
      assert tool.every_time?, "it asks every time (#{why})"
      assert_not @agent.workspace.approvals.allows?(tool), "her ask lets nothing through that asks every time (#{why})"
      assert invocation.awaiting_person?, "it waits for her (#{why})"
    end

    # Her assistant's call as the sidecar makes it, through the ledger.
    def create_event(call_id, arguments)
      payload = invocation_payload(@conversation.reload, tool: "mcp__calendar__create_event", arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: "mcp__calendar__create_event",
        arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: call_id)
    end

    def receive_send_text
      arguments = { "to" => SAM, "body" => "Leslieville Library opens at 10am." }
      payload = invocation_payload(@conversation.reload, tool: "send_text", arguments: arguments, call_id: "t1")
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: "t1", tool: "send_text", arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: "t1")
    end

    def send_text
      Tool::SendText.new(@conversation.invocations.create!(task_id: "7", call_id: "c1", tool_name: "send_text",
        arguments: { "to" => SAM, "body" => "Leslieville Library opens at 10am." }, digest: "d"))
    end
end
