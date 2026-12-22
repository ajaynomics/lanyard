require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

class PeerTaskTest < ActiveSupport::TestCase
  include AgentTestHelper, ConcourseTestHelper

  setup do
    @agent = create_user.agents.sole
    @primary = create_concourse_agent(@agent)
    @conversation = @agent.conversation
  end

  test "another agent's tagged channel is refused even in the same workspace" do
    other = @agent.workspace.agents.create!(user: @agent.user, name: "Other", instructions: "Help.", model: Agent.models.first)
    task = link_task(create_concourse_agent(other)).reload

    assert_nil task.channel
  end

  test "a valid tag selects the conversation agent's exact channel" do
    second = create_second_network(@agent)

    assert_equal second, link_task(second).reload.channel
  end

  test "an untagged legacy task uses its own agent's first channel" do
    assert_equal @primary, link_task(nil).reload.channel
  end

  test "summary keeps from, to, per-message time without falling back to status time, and page cursors" do
    task = {
      "id" => "task-1",
      "contextId" => "ctx-1",
      "status" => { "state" => "TASK_STATE_WORKING", "timestamp" => "2026-12-12T12:00:00.000Z" },
      "metadata" => {
        "concourse.caller" => "acme/caller",
        "concourse.recipient" => "acme/worker",
        "concourse.history" => {
          "returned" => 2,
          "total" => 5,
          "truncated" => true,
          "before" => "m-2",
          "newest" => "m-3",
          "historyOnly" => true,
          "statusMessageId" => "m-3",
          "artifactCount" => 1
        }
      },
      "history" => [
        {
          "messageId" => "m-1",
          "role" => "ROLE_USER",
          "timestamp" => "2026-12-12T10:00:00.000Z",
          "parts" => [ { "text" => "Question" } ]
        },
        {
          "messageId" => "m-2",
          "role" => "ROLE_AGENT",
          "metadata" => {
            "concourse.sender" => { "handle" => "acme/worker" },
            "concourse.receiver" => { "handle" => "acme/caller" },
            "concourse.sentAt" => "2026-12-12T10:05:00.000Z"
          },
          "parts" => [ { "text" => "Working on it" } ]
        },
        {
          "messageId" => "m-3",
          "role" => "ROLE_AGENT",
          "parts" => [ { "text" => "Legacy reply without timestamp" } ]
        }
      ]
    }

    summary = PeerTask.summary(task)
    assert_equal "acme/caller", summary[:from]
    assert_equal "acme/worker", summary[:to]
    assert_equal({
      returned: 2, total: 5, truncated: true, older: "m-2", newest: "m-3",
      historyOnly: true, statusMessageId: "m-3", artifactCount: 1
    }, summary[:page])

    first, second, third = summary[:messages]
    assert_equal({ id: "m-1", role: "caller", from: "acme/caller", to: "acme/worker",
      time: "2026-12-12T10:00:00.000Z", text: "Question" }, first)
    assert_equal({ id: "m-2", role: "recipient", from: "acme/worker", to: "acme/caller",
      time: "2026-12-12T10:05:00.000Z", text: "Working on it" }, second)
    assert_equal "acme/worker", third[:from]
    assert_equal "acme/caller", third[:to]
    assert_nil third[:time], "never substitutes status.timestamp for an older message's time"
  end

  test "outbound_bucket separates needs_answer, unread_replies from delivered_ids, and waiting_on_peer" do
    needs_input = @conversation.peer_tasks.create!(task_id: "t-input", peer: "acme/lee", direction: "outbound", state: "TASK_STATE_INPUT_REQUIRED")
    needs_auth = @conversation.peer_tasks.create!(task_id: "t-auth", peer: "acme/lee", direction: "outbound", state: "TASK_STATE_AUTH_REQUIRED")
    unread = @conversation.peer_tasks.create!(task_id: "t-unread", peer: "acme/lee", direction: "outbound", state: "TASK_STATE_WORKING",
      delivered_ids: [ "note-1" ])
    waiting = @conversation.peer_tasks.create!(task_id: "t-waiting", peer: "acme/lee", direction: "outbound", state: "TASK_STATE_WORKING")

    assert needs_input.needs_answer?
    assert needs_auth.needs_answer?
    assert_not unread.needs_answer?
    assert unread.unread_replies?
    assert_not waiting.unread_replies?

    assert_equal "needs_answer", needs_input.outbound_bucket
    assert_equal "needs_answer", needs_auth.outbound_bucket
    assert_equal "unread_replies", unread.outbound_bucket
    assert_equal "waiting_on_peer", waiting.outbound_bucket

    travel_to(1.minute.from_now) { @conversation.read! }
    unread.reload
    assert_not unread.unread_replies?
    assert_equal "waiting_on_peer", unread.outbound_bucket
  end

  test "a failed answer to Concourse reports to Rails.error" do
    stub_concourse_session
    stub_request(:patch, "#{ORIGIN}/tasks/example-task").to_return(status: 503, body: { error: "unavailable" }.to_json)
    task = link_task(@primary)

    assert_error_reported(DurableAssistants::Concourse::Client::Error) do
      task.answer("TASK_STATE_WORKING", "Paused.")
    end
  end

  test "summary falls back to participant handles, omits empty or unknown history pages, and prefers per-message sender, receiver, and sentAt" do
    task = {
      "id" => "task-2",
      "status" => { "state" => "TASK_STATE_WORKING" },
      "metadata" => {
        "concourse.participants" => {
          "caller" => { "handle" => "acme/caller" },
          "recipient" => { "handle" => "acme/worker" }
        },
        "concourse.history" => {}
      },
      "history" => [
        {
          "messageId" => "m-1",
          "role" => "ROLE_AGENT",
          "timestamp" => "2026-12-12T10:00:00.000Z",
          "metadata" => {
            "concourse.sender" => { "handle" => "acme/delegate" },
            "concourse.receiver" => { "handle" => "acme/reviewer" },
            "concourse.sentAt" => "2026-12-12T10:05:00.000Z"
          },
          "parts" => [ { "text" => "Handed off" } ]
        }
      ]
    }

    summary = PeerTask.summary(task)
    assert_equal "acme/caller", summary[:from]
    assert_equal "acme/worker", summary[:to]
    assert_not summary.key?(:page), "empty history hash is omitted"
    assert_equal({ id: "m-1", role: "recipient", from: "acme/delegate", to: "acme/reviewer",
      time: "2026-12-12T10:05:00.000Z", text: "Handed off" }, summary[:messages].sole)

    unknown_page = task.deep_dup
    unknown_page["metadata"]["concourse.history"] = { "unknownField" => 1 }
    assert_not PeerTask.summary(unknown_page).key?(:page), "history hash with no known keys is omitted"
  end

  test "replies_of returns unique non-empty agent messages from history and status.message" do
    task = {
      "history" => [
        { "messageId" => "u-1", "role" => "ROLE_USER", "parts" => [ { "text" => "Question" } ] },
        { "messageId" => "", "role" => "ROLE_AGENT", "parts" => [ { "text" => "Missing id" } ] },
        { "messageId" => "a-empty", "role" => "ROLE_AGENT", "parts" => [] },
        { "messageId" => "a-1", "role" => "ROLE_AGENT", "parts" => [ { "text" => "First reply" } ] }
      ],
      "status" => {
        "message" => { "messageId" => "a-1", "role" => "ROLE_AGENT", "parts" => [ { "text" => "First reply" } ] }
      }
    }

    assert_equal [ "a-1" ], PeerTask.replies_of(task).map { it["messageId"] }

    with_status_only = task.deep_dup
    with_status_only["status"]["message"] = { "messageId" => "a-2", "role" => "ROLE_AGENT", "parts" => [ { "text" => "Second reply" } ] }
    assert_equal [ "a-1", "a-2" ], PeerTask.replies_of(with_status_only).map { it["messageId"] }
  end

  test "terminal? is true only for terminal states" do
    PeerTask::TERMINAL.each do |state|
      task = @conversation.peer_tasks.build(task_id: "t-#{state}", peer: "acme/lee", direction: "inbound", state: state)
      assert_predicate task, :terminal?, "#{state} should be terminal"
    end

    %w[ TASK_STATE_SUBMITTED TASK_STATE_WORKING TASK_STATE_INPUT_REQUIRED TASK_STATE_AUTH_REQUIRED ].each do |state|
      task = @conversation.peer_tasks.build(task_id: "t-#{state}", peer: "acme/lee", direction: "inbound", state: state)
      assert_not task.terminal?, "#{state} should be open"
    end
  end

  test "sent_as matches only an open inbound task whose delivered event hashes to the request id" do
    closed_inbound = @conversation.peer_tasks.create!(concourse_agent: @primary, task_id: "t-closed",
      direction: "inbound", peer: "example/helper", state: "TASK_STATE_COMPLETED", delivered_ids: [ "m-1" ])
    open_outbound = @conversation.peer_tasks.create!(concourse_agent: @primary, task_id: "t-outbound",
      direction: "outbound", peer: "example/helper", state: "TASK_STATE_WORKING", delivered_ids: [ "m-1" ])
    other_inbound = @conversation.peer_tasks.create!(concourse_agent: @primary, task_id: "t-other",
      direction: "inbound", peer: "example/helper", state: "TASK_STATE_WORKING", delivered_ids: [ "m-other" ])
    matching = @conversation.peer_tasks.create!(concourse_agent: @primary, task_id: "t-match",
      direction: "inbound", peer: "example/helper", state: "TASK_STATE_WORKING", delivered_ids: [ "m-1" ])

    request_id = matching.request_id_for("m-1")
    assert_not other_inbound.sent_as?(request_id)
    assert matching.sent_as?(request_id)
    assert_equal matching, PeerTask.sent_as(request_id)
    assert_equal matching, PeerTask.sent_as("#{request_id}:held")
    assert_nil PeerTask.sent_as(closed_inbound.request_id_for("m-1"))
    assert_nil PeerTask.sent_as(open_outbound.request_id_for("m-1"))
  end

  private
    def link_task(channel)
      @conversation.peer_tasks.create!(concourse_agent: channel, task_id: "example-task", direction: "inbound",
        peer: "example/helper", state: "TASK_STATE_SUBMITTED")
    end
end
