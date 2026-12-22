require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/concourse_test_helper"

class Tool::ConcourseTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ConcourseTestHelper
  include ActiveJob::TestHelper

  setup do
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent, durable_id: "12")
  end

  test "an agent has the concourse_ tools only when it is on Concourse" do
    definition = @agent.conversation.definition
    assert_not_includes definition.fetch(:tools).pluck(:name), "concourse_send"
    assert_not_includes definition.fetch(:lookup).pluck(:name), "concourse_find"

    create_concourse_agent(@agent)
    conversation = @agent.reload.conversation
    definition = conversation.definition

    assert_equal %w[ concourse_get concourse_send concourse_reply ], definition.fetch(:tools).pluck(:name).grep(/concourse/)
    assert_equal %w[ concourse_find ], definition.fetch(:lookup).pluck(:name).grep(/concourse/)
    assert_equal :approval, conversation.tool("concourse_send").asks
    assert_nil conversation.tool("concourse_reply").asks
    assert_nil conversation.tool("concourse_find").asks
    assert(conversation.tools.grep(/Concourse/).all? { it.effect == :external })
  end

  test "find lists the organization's agents" do
    create_concourse_agent(@agent)
    stub_concourse_session
    stub_request(:get, "#{ORIGIN}/agents?query=travel")
      .to_return(body: { agents: [ { handle: "acme/travel", name: "Travel", description: "Books trips" } ] }.to_json)

    outcome = receive("concourse_find", "query" => "travel")

    assert_equal({ agents: [ { address: "acme/travel", name: "Travel", description: "Books trips", network: "acme" } ] }, outcome[:result])
  end

  test "a send asks first, then goes once under a messageId named by the call, and links the task" do
    create_concourse_agent(@agent)
    stub_concourse_session
    message_ids = []
    stub_request(:post, "#{ORIGIN}/a2a/acme/acme/travel")
      .with { |request| message_ids << JSON.parse(request.body).dig("params", "message", "messageId") }
      .to_return(body: { jsonrpc: "2.0", id: "x", result: { task: concourse_task(id: "task-9", context_id: "ctx-9") } }.to_json)

    assert_equal "waiting", receive("concourse_send", "to" => "acme/travel", "text" => "Find me a flight")[:status]
    assert_empty message_ids
    @conversation.invocations.sole.approve!(by: @alice)

    outcome = receive("concourse_send", "to" => "acme/travel", "text" => "Find me a flight")
    assert_equal "task-9", outcome.dig(:result, :taskId)
    assert_equal [ "durable-assistants:12:7:toolu_1" ], message_ids
    peer_task = @conversation.peer_tasks.sole
    assert_equal [ "outbound", "acme/travel", "ctx-9" ], [ peer_task.direction, peer_task.peer, peer_task.context_id ]

    # A crash after the send: the ledger runs the call again, which reads what
    # its dispatch recorded and sends nothing.
    invocation = @conversation.invocations.sole
    invocation.update_columns(state: "running", updated_at: 10.minutes.ago)
    invocation.advance
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal [ "durable-assistants:12:7:toolu_1" ], message_ids
    assert_equal "task-9", invocation.reload.result["taskId"]
    assert_equal 1, @conversation.peer_tasks.count
  end

  # The case of #86, on Concourse: it took a send and gave no answer in time;
  # the call failed saying it "may have been delivered", and the agent could
  # send the same words again, as a new message.
  test "Concourse takes a send and hangs past the wait: the call says sent, with its task, and the agent's retry sends nothing" do
    create_concourse_agent(@agent)
    stub_concourse_session
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)
    taken = concourse_taking_then_hanging

    outcome = receive("concourse_send", "to" => "acme/travel", "text" => "Find me a flight")
    assert_equal({ taskId: "task-9", state: "TASK_STATE_SUBMITTED", network: "acme", note: "Sent. The answer will come to you as a new message." },
      outcome[:result], "sent, not failed")
    assert_equal [ "outbound", "acme/travel", "ctx-task-9" ], @conversation.peer_tasks.sole.values_at(:direction, :peer, :context_id)

    retry_outcome = receive("concourse_send", "to" => "acme/travel", "text" => "Find me a flight", call_id: "toolu_2")
    assert retry_outcome[:isError]
    assert_match(%r{This same message went to acme/travel at .* \(Concourse id task-9\), so it wasn't sent again}, retry_outcome.dig(:result, :error))
    assert_equal 1, taken.size, "sent once"

    travel(Dispatch::REPEAT_WITHIN + 1.minute) { receive("concourse_send", "to" => "acme/travel", "text" => "Find me a flight", call_id: "toolu_3") }
    assert_equal 2, taken.size, "the same words later are a new message"
  end

  test "one Concourse doesn't list yet is unknown with its key, a retry meanwhile sends nothing, and once listed the agent is told it went" do
    create_concourse_agent(@agent)
    stub_concourse_session
    told = []
    install_sidecar_settings
    stub_request(:post, %r{/v1/conversations/12/submissions}).to_return do |request|
      told << JSON.parse(request.body)
      { status: 202, body: { id: told.size, status: "queued" }.to_json }
    end
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)
    taken = concourse_taking_then_hanging(listed_after: 3.minutes)

    outcome = receive("concourse_send", "to" => "acme/travel", "text" => "Hi")
    dispatch = @conversation.invocations.find_by!(call_id: "toolu_1").dispatch
    assert_equal({ unknown: "acme/travel", network: "acme", key: dispatch.key, note: Tool::ConcourseSend::UNCONFIRMED }, outcome[:result])
    assert dispatch.checking?
    assert_empty @conversation.peer_tasks

    retry_outcome = receive("concourse_send", "to" => "acme/travel", "text" => "Hi", call_id: "toolu_2")
    assert_match(/may have gone and is still being checked \(key #{dispatch.key}\), so it wasn't sent again/, retry_outcome.dig(:result, :error))

    travel(Dispatch::CHECK_AFTER + 1.second) { perform_enqueued_jobs(only: DispatchCheckJob, at: Time.current) }
    assert dispatch.reload.checking?, "not listed yet: checked again later"
    travel(10.minutes) do
      perform_enqueued_jobs(only: DispatchCheckJob, at: Time.current)
      perform_enqueued_jobs(only: DispatchReportJob)
    end
    assert_equal [ "sent", "task-9" ], [ dispatch.reload.state, dispatch.provider_id ]
    assert_match(/concourse_send .*Hi.*went after all: its id is task-9\. Don't send it again/, told.sole["content"])
    assert_equal "task-9", @conversation.peer_tasks.sole.task_id, "linked, so its answer reaches the agent"
    assert_equal 1, taken.size, "sent once"
  ensure
    remove_sidecar_settings
  end

  test "a call whose send was recorded never sends again, even if its job runs twice: it asks for the receipt instead" do
    create_concourse_agent(@agent)
    stub_concourse_session
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)
    taken = concourse_taking_then_hanging(listed_after: 1.day)
    first = receive("concourse_send", "to" => "acme/travel", "text" => "Hi")
    assert first[:result][:unknown]

    invocation = @conversation.invocations.sole
    invocation.update_columns(state: "running", result: nil)
    travel(1.day + 1.minute) { invocation.call_outside }
    assert_equal 1, taken.size
    assert_equal "task-9", invocation.reload.result.dig("taskId"), "found by its receipt, not sent again"
  end

  test "no receipt an hour on is never called not sent: it stays unknown, and a retry is refused until a person says" do
    create_concourse_agent(@agent)
    stub_concourse_session
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)
    taken = concourse_taking_then_hanging(listed_after: 1.day)
    receive("concourse_send", "to" => "acme/travel", "text" => "Hi")
    dispatch = @conversation.invocations.sole.dispatch

    travel(Dispatch::NOT_LISTED_AFTER + 1.minute) { dispatch.check }
    assert dispatch.reload.unknown?
    retry_outcome = travel(Dispatch::NOT_LISTED_AFTER + 2.minutes) { receive("concourse_send", "to" => "acme/travel", "text" => "Hi", call_id: "toolu_2") }
    assert_match(/whether it did is still unknown \(key #{dispatch.key}\), so it wasn't sent again/, retry_outcome.dig(:result, :error))
    assert_equal 1, taken.size
  end

  test "Concourse refusing a send outright is not sent, and may be sent again" do
    create_concourse_agent(@agent)
    stub_concourse_session
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)
    stub_request(:post, "#{ORIGIN}/a2a/acme/acme/travel").to_return(status: 403, body: { reason: "not_a_member" }.to_json)

    outcome = receive("concourse_send", "to" => "acme/travel", "text" => "Hi")
    assert outcome[:isError]
    assert @conversation.invocations.sole.dispatch.not_sent?
    assert receive("concourse_send", "to" => "acme/travel", "text" => "Hi", call_id: "toolu_2")[:isError], "asked again, and refused again"
    assert_requested :post, "#{ORIGIN}/a2a/acme/acme/travel", times: 2
  end

  # Every new recipient counts, its own organization's too (Workspace::OutboundContact).
  test "in a self-serve workspace each new Concourse recipient counts against the daily allowance; a known one doesn't" do
    @agent.workspace.update!(self_serve: true, concourse_home: "acme")
    create_concourse_agent(@agent)
    stub_concourse_session
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)
    travel = stub_request(:post, "#{ORIGIN}/a2a/acme/acme/travel")
      .to_return(body: { jsonrpc: "2.0", id: "x", result: { task: concourse_task(id: "task-9", context_id: "ctx-9") } }.to_json)

    with_setting(:concourse, :install_client_id, "sample-install") do
      with_setting(:concourse, :install_client_secret, "install-secret") do
        with_setting(:app, :self_serve_daily_new_recipients, 1) do
          assert_equal "task-9", receive("concourse_send", "to" => "acme/travel", "text" => "Find me a flight").dig(:result, :taskId)
          refused = receive("concourse_send", "to" => "acme/hotel", "text" => "Find me a room", call_id: "toolu_2")
          assert_match Workspace::OutboundContact::LIMIT_REACHED, refused.dig(:result, :error).to_s
          assert_equal "task-9", receive("concourse_send", "to" => "acme/travel", "text" => "And a train", call_id: "toolu_3").dig(:result, :taskId)
        end
      end
    end
    assert_requested travel, times: 2
    assert_not_requested :post, "#{ORIGIN}/a2a/acme/acme/hotel"
  end

  # The limit caps reaching out; a reply goes only to a peer who already wrote (docs/permissions.md).
  test "at the daily limit a self-serve agent still replies on a task a peer sent, while a send to a new recipient is refused" do
    @agent.workspace.update!(self_serve: true, concourse_home: "acme")
    create_concourse_agent(@agent)
    stub_concourse_session
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)
    @conversation.peer_tasks.create!(task_id: "task-1", peer: "acme/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED")
    reply = stub_request(:patch, "#{ORIGIN}/tasks/task-1").to_return(body: concourse_task(state: "TASK_STATE_COMPLETED").to_json)

    with_setting(:concourse, :install_client_id, "sample-install") do
      with_setting(:concourse, :install_client_secret, "install-secret") do
        with_setting(:app, :self_serve_daily_new_recipients, 0) do
          refused = receive("concourse_send", "to" => "acme/travel", "text" => "Find me a flight")
          assert_match Workspace::OutboundContact::LIMIT_REACHED, refused.dig(:result, :error).to_s
          answered = receive("concourse_reply", "task_id" => "task-1", "state" => "completed", "text" => "Done.", call_id: "toolu_2")
          assert_equal "TASK_STATE_COMPLETED", answered.dig(:result, :state)
        end
      end
    end
    assert_requested reply, times: 1
    assert_not_requested :post, "#{ORIGIN}/a2a/acme/acme/travel"
  end

  # A2A finished tasks never restart, so Concourse refuses another message on
  # one, and an agent's follow-up was lost (#4).
  test "a follow-up on a finished task starts a new task in the same conversation, naming it, and the finished one stays finished" do
    create_concourse_agent(@agent)
    stub_concourse_session
    sent = concourse_with_finished_task

    assert_equal "waiting", receive("concourse_send", "to" => "acme/travel", "text" => "One more thing", "task_id" => "task-9")[:status]
    assert_empty sent, "the card is asked first"
    @conversation.invocations.sole.approve!(by: @alice)
    outcome = receive("concourse_send", "to" => "acme/travel", "text" => "One more thing", "task_id" => "task-9")

    assert_equal({ taskId: "task-10", state: "TASK_STATE_SUBMITTED", network: "acme",
      note: "Task task-9 was already finished, so this message started a new task, task-10, in the same conversation. #{Tool::ConcourseSend::SENT}" },
      outcome[:result])
    refused, started = sent
    assert_equal 2, sent.size
    assert_equal [ "task-9", nil ], [ refused["taskId"], started["taskId"] ], "nothing more is sent on the finished task"
    assert_equal [ "ctx-9", [ "task-9" ] ], started.values_at("contextId", "referenceTaskIds")
    assert_equal [ "durable-assistants:12:7:toolu_1" ], sent.pluck("messageId").uniq

    assert_equal "TASK_STATE_COMPLETED", @conversation.peer_tasks.find_by!(task_id: "task-9").state, "it stays finished"
    new_task = @conversation.peer_tasks.find_by!(task_id: "task-10")
    assert_equal [ "outbound", "acme/travel", "ctx-9", @agent.concourse_agent ], [ new_task.direction, new_task.peer, new_task.context_id, new_task.channel ]
    assert_equal [ "sent", "task-10" ], @conversation.invocations.sole.dispatch.values_at(:state, :provider_id)
  end

  test "a follow-up whose new task got no answer is found by its receipt from its recipient, and not sent again" do
    create_concourse_agent(@agent)
    stub_concourse_session
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)
    sent = concourse_with_finished_task(started: :hangs)
    asked = []
    stub_request(:post, "#{ORIGIN}/a2a/acme/concourse/network-acme").to_return do |request|
      asked << JSON.parse(request.body).dig("params", "message", "parts", 0, "data")
      # As Concourse does: asked on the finished task, it lists only that task's messages.
      found = asked.last["recipient"] == "acme/travel" && sent.any? { it["messageId"] == asked.last["messageId"] && !it["taskId"] }
      receipt = found ? { state: "accepted", accepted: true, taskId: "task-10", taskStatus: "TASK_STATE_SUBMITTED" } : { state: "absent", accepted: false }
      { body: { jsonrpc: "2.0", id: "x", result: { message: { messageId: "n-1", role: "ROLE_AGENT", parts: [ { data: receipt } ] } } }.to_json }
    end

    outcome = receive("concourse_send", "to" => "acme/travel", "text" => "One more thing", "task_id" => "task-9")

    assert_equal "task-10", outcome.dig(:result, :taskId)
    assert_match(/started a new task, task-10, in the same conversation/, outcome.dig(:result, :note))
    assert_equal [ { "operation" => "delivery", "messageId" => "durable-assistants:12:7:toolu_1", "recipient" => "acme/travel" } ], asked
    assert_equal 2, sent.size, "the new task is sent once"
    assert_equal [ "sent", "task-10" ], @conversation.invocations.sole.dispatch.values_at(:state, :provider_id)
    assert_equal "ctx-9", @conversation.peer_tasks.find_by!(task_id: "task-10").context_id
  end

  test "a follow-up that got no answer, or one not understood, never starts a new task: it is checked" do
    create_concourse_agent(@agent)
    stub_concourse_session
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)
    @conversation.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", context_id: "ctx-9", state: "TASK_STATE_COMPLETED")
    sent = []
    answers = [ -> { raise Net::ReadTimeout }, -> { { body: { jsonrpc: "2.0", id: "x", result: {} }.to_json } } ]
    stub_request(:post, "#{ORIGIN}/a2a/acme/acme/travel").to_return do |request|
      sent << JSON.parse(request.body).dig("params", "message")
      answers[sent.size - 1].call
    end
    stub_concourse(:post, "a2a/acme/concourse/network-acme", { jsonrpc: "2.0", id: "x",
      result: { message: { messageId: "n-1", role: "ROLE_AGENT", parts: [ { data: { state: "absent", accepted: false } } ] } } })

    [ "One more thing", "And another" ].each_with_index do |text, index|
      outcome = receive("concourse_send", "to" => "acme/travel", "text" => text, "task_id" => "task-9", call_id: "toolu_#{index + 1}")
      assert_equal Tool::ConcourseSend::UNCONFIRMED, outcome.dig(:result, :note)
      assert @conversation.invocations.find_by!(call_id: "toolu_#{index + 1}").dispatch.checking?
    end
    assert_equal [ "task-9", "task-9" ], sent.pluck("taskId"), "no new task"
    assert_equal [ "task-9" ], @conversation.peer_tasks.pluck(:task_id)
  end

  test "a follow-up refused for another reason starts no new task" do
    create_concourse_agent(@agent)
    stub_concourse_session
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)
    @conversation.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", context_id: "ctx-9", state: "TASK_STATE_COMPLETED")
    refusal = { code: -32004, message: "Unsupported operation",
      data: [ { "@type" => "type.googleapis.com/google.rpc.ErrorInfo", reason: "UNSUPPORTED_OPERATION", domain: "a2a-protocol.org" } ] }
    stub_concourse(:post, "a2a/acme/acme/travel", { jsonrpc: "2.0", id: "x", error: refusal })

    outcome = receive("concourse_send", "to" => "acme/travel", "text" => "One more thing", "task_id" => "task-9")

    assert_match(/Concourse refused the message: Unsupported operation/, outcome.dig(:result, :error))
    assert @conversation.invocations.sole.dispatch.not_sent?
    assert_requested :post, "#{ORIGIN}/a2a/acme/acme/travel", times: 1
    assert_equal [ "task-9" ], @conversation.peer_tasks.pluck(:task_id)
  end

  test "a reply needs a task a peer sent this agent, and an explicit state" do
    create_concourse_agent(@agent)
    stub_concourse_session
    reply = stub_request(:patch, "#{ORIGIN}/tasks/task-1")
      .with(body: { state: "TASK_STATE_INPUT_REQUIRED", message: { parts: [ { text: "Which day?" } ] } }.to_json)
      .to_return(body: concourse_task(state: "TASK_STATE_INPUT_REQUIRED").to_json)

    refused = receive("concourse_reply", "task_id" => "task-1", "state" => "input_required", "text" => "Which day?")
    assert_match(/not one a peer sent this agent/, refused.dig(:result, :error))
    assert_not_requested reply

    other = create_conversation(@agent, durable_id: "13")
    other.peer_tasks.create!(task_id: "task-1", peer: "acme/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED")
    @conversation.peer_tasks.create!(task_id: "task-1", peer: "acme/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED")
    outcome = receive("concourse_reply", "task_id" => "task-1", "state" => "input_required", "text" => "Which day?", call_id: "toolu_2")

    assert_equal({ taskId: "task-1", state: "TASK_STATE_INPUT_REQUIRED" }, outcome[:result])
    assert_equal "TASK_STATE_INPUT_REQUIRED", @conversation.peer_tasks.sole.state
    assert_invalid = receive("concourse_reply", "task_id" => "task-1", "state" => "done", "text" => "x", call_id: "toolu_3")
    assert_match(/Invalid arguments/, assert_invalid.dig(:result, :error))
  end

  # The live case (#238): the job role was minutes behind, a reply's job began
  # 8 minutes after it was queued, and by then the call had been failed as
  # lost, so the reply was never sent and the peer's task stayed open.
  test "a reply whose job is still queued 8 minutes on is not lost: it waits, and goes once the job runs" do
    create_concourse_agent(@agent)
    stub_concourse_session
    @conversation.peer_tasks.create!(task_id: "task-1", peer: "acme/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED")
    reply = stub_request(:patch, "#{ORIGIN}/tasks/task-1").to_return(body: concourse_task(state: "TASK_STATE_COMPLETED").to_json)
    arguments = { "task_id" => "task-1", "state" => "completed", "text" => "Done." }
    payload = invocation_payload(@conversation, tool: "concourse_reply", arguments: arguments, call_id: "toolu_1")
    ask = -> { Invocation.receive(@conversation, task_id: payload[:taskId], call_id: "toolu_1", tool: "concourse_reply",
      arguments: arguments, digest: payload[:digest]).deep_symbolize_keys }

    assert_equal "waiting", ask.call[:status]
    travel 8.minutes do
      assert_equal "waiting", ask.call[:status], "its job has not begun the call, so nothing has happened yet"
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_equal "TASK_STATE_COMPLETED", ask.call.dig(:result, :state)
    end
    assert_requested reply, times: 1
    assert_equal "TASK_STATE_COMPLETED", @conversation.peer_tasks.sole.state
  end

  test "get reads only a task linked to this conversation, marked as peer content" do
    create_concourse_agent(@agent)
    stub_concourse_session
    @conversation.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    stub_concourse(:get, "api/tasks/task-9?historyLength=20", concourse_task(id: "task-9", state: "TASK_STATE_COMPLETED", status_message: [ "a-1", "Booked." ]))

    outcome = receive("concourse_get", "task_id" => "task-9")
    assert_equal "Booked.", outcome.dig(:result, :answer)
    assert outcome.dig(:result, :untrustedPeerContent)
    assert_equal "TASK_STATE_COMPLETED", @conversation.peer_tasks.sole.state

    assert receive("concourse_get", "task_id" => "task-other", call_id: "toolu_2")[:isError]
  end

  # The 48-hour Lanyard audit (Item 7b): 31 of 76 concourse_get calls named a task a peer only mentioned, which
  # get refuses. Its description says so, and what to do instead.
  test "get's description and its task_id say it reads only a task sent or received in this conversation, never one a peer mentions" do
    tool = Tool::ConcourseGet
    assert_match "only a task a peer sent you in this conversation, or one you sent from it", tool.description
    assert_match "A task id a peer mentions in its words is not one of these, and is refused: ask that peer about it.", tool.description
    assert_equal "A task a peer sent you in this conversation, or one you sent from it.", tool.arguments.fetch("task_id")["description"]

    create_concourse_agent(@agent)
    outcome = receive("concourse_get", "task_id" => "task-a-peer-mentioned")
    assert outcome[:isError]
    assert_match "Task task-a-peer-mentioned is not one this agent sent or received", outcome.to_json
  end

  test "get passes last, before, since, and history_only and fails explicitly with over_limit on a 69 KB result" do
    create_concourse_agent(@agent)
    stub_concourse_session
    @conversation.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_WORKING")

    paged_task = concourse_task(
      id: "task-9",
      state: "TASK_STATE_WORKING",
      metadata: {
        "concourse.recipient" => "acme/travel",
        "concourse.history" => { "returned" => 1, "total" => 4, "truncated" => true, "before" => "m-1", "newest" => "m-2" }
      },
      messages: []
    )
    paged_task["history"] = [
      {
        "messageId" => "m-2",
        "role" => "ROLE_AGENT",
        "metadata" => {
          "concourse.sender" => { "handle" => "acme/travel" },
          "concourse.receiver" => { "handle" => "acme/assistant" },
          "concourse.sentAt" => "2026-12-12T10:05:00.000Z"
        },
        "parts" => [ { "text" => "Partial update" } ]
      }
    ]
    stub_concourse(:get, "api/tasks/task-9?historyLength=5&historyBefore=m-3&historySince=m-1&historyOnly=true", paged_task)

    outcome = receive("concourse_get", "task_id" => "task-9", "last" => 5, "before" => "m-3", "since" => "m-1", "history_only" => true)
    assert_not outcome[:isError], outcome.inspect
    assert_equal({ returned: 1, total: 4, truncated: true, older: "m-1", newest: "m-2" }, outcome.dig(:result, :page))
    assert_equal [ { id: "m-2", role: "recipient", from: "acme/travel", to: "acme/assistant",
      time: "2026-12-12T10:05:00.000Z", text: "Partial update" } ], outcome.dig(:result, :messages)

    huge = concourse_task(id: "task-9", state: "TASK_STATE_WORKING", messages: [])
    huge["history"] = Array.new(4) do |index|
      {
        "messageId" => "big-#{index}",
        "role" => "ROLE_AGENT",
        "parts" => [ { "text" => ("x" * 18_000) } ]
      }
    end
    assert_operator JSON.generate(huge).bytesize, :>, 69 * 1024
    stub_concourse(:get, "api/tasks/task-9?historyLength=20", huge)

    over = receive("concourse_get", "task_id" => "task-9", call_id: "toolu_over")
    assert over[:isError]
    assert_match(/\Aover_limit:/, over.dig(:result, :error))
    assert_not_includes @conversation.peer_tasks.sole.reload.delivered_ids, "big-0"
  end

  test "once get has read a task the agent sent, the peer's notes on it are read and don't arrive again as mail" do
    concourse_agent = create_concourse_agent(@agent)
    stub_concourse_session
    install_sidecar_settings
    told = stub_request(:post, %r{/v1/conversations/12/submissions}).to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    stub_concourse(:get, "agents/7/tasks?pageSize=50", { tasks: [], blockedTasks: [], nextPageToken: "" })
    @conversation.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", state: "TASK_STATE_SUBMITTED")
    task = concourse_task(id: "task-9", state: "TASK_STATE_WORKING", caller: "acme/assistant", status_message: [ "a-2", "Two options found." ])
    task["history"] += [ [ "a-1", "Looking now." ], [ "a-2", "Two options found." ] ].map { |id, text| { "messageId" => id, "role" => "ROLE_AGENT", "parts" => [ { "text" => text } ] } }
    stub_concourse(:get, "api/tasks/task-9?historyLength=20", task)
    stub_concourse(:get, "api/tasks/task-9", task)

    assert_equal [ "Looking now.", "Two options found." ], receive("concourse_get", "task_id" => "task-9").dig(:result, :messages).last(2).pluck(:text)
    assert_equal [ "a-1", "a-2" ], @conversation.peer_tasks.sole.delivered_ids

    concourse_agent.sweep
    assert_not_requested told
  ensure
    remove_sidecar_settings
  end

  test "with two networks a new send must name one, and is refused before anyone is asked; named, it goes and is tagged there" do
    first = create_concourse_agent(@agent)
    second = create_second_network(@agent)
    stub_concourse_session
    sent = stub_request(:post, %r{\A#{ORIGIN}/a2a/}).with(headers: { "Authorization" => "Bearer #{SECOND_TOKEN}" })
      .to_return(body: { jsonrpc: "2.0", id: "x", result: { task: concourse_task(id: "task-9", context_id: "ctx-9") } }.to_json)

    refused = receive("concourse_send", "to" => "example/travel", "text" => "Hi")
    assert_equal "Assistant is on more than one network. Name the network: acme or example.", refused.dig(:result, :error)
    assert_equal "failed", @conversation.invocations.sole.state, "nobody is asked to allow it"
    refused = receive("concourse_send", "to" => "example/travel", "text" => "Hi", "network" => "elsewhere", call_id: "toolu_2")
    assert_equal "Assistant is not on network elsewhere. Its networks: acme or example.", refused.dig(:result, :error)

    receive("concourse_send", "to" => "example/travel", "text" => "Hi", "network" => "example", call_id: "toolu_3")
    @conversation.invocations.find_by(call_id: "toolu_3").approve!(by: @alice)
    outcome = receive("concourse_send", "to" => "example/travel", "text" => "Hi", "network" => "example", call_id: "toolu_3")

    assert_equal "example", outcome.dig(:result, :network)
    assert_requested sent, times: 1
    assert_requested :post, "#{ORIGIN}/a2a/example/example/travel"
    assert_equal second, @conversation.peer_tasks.sole.concourse_agent
    assert_not_equal first, @conversation.peer_tasks.sole.channel
  end

  test "a reply, a read and a follow-up go on the network the task came or went on, whatever is named" do
    create_concourse_agent(@agent)
    second = create_second_network(@agent)
    stub_concourse_session
    @conversation.peer_tasks.create!(task_id: "task-1", peer: "example/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED", concourse_agent: second)
    @conversation.peer_tasks.create!(task_id: "task-9", peer: "example/travel", direction: "outbound", state: "TASK_STATE_INPUT_REQUIRED", concourse_agent: second)
    on_second = { "Authorization" => "Bearer #{SECOND_TOKEN}" }
    reply = stub_request(:patch, "#{ORIGIN}/tasks/task-1").with(headers: on_second).to_return(body: concourse_task(state: "TASK_STATE_COMPLETED").to_json)
    read = stub_request(:get, "#{ORIGIN}/api/tasks/task-9?historyLength=20").with(headers: on_second).to_return(body: concourse_task(id: "task-9").to_json)
    follow = stub_request(:post, "#{ORIGIN}/a2a/example/example/travel").with(headers: on_second)
      .to_return(body: { jsonrpc: "2.0", id: "x", result: { task: concourse_task(id: "task-9", context_id: "ctx-9") } }.to_json)

    assert_equal "TASK_STATE_COMPLETED", receive("concourse_reply", "task_id" => "task-1", "state" => "completed", "text" => "Done.").dig(:result, :state)
    assert_equal "task-9", receive("concourse_get", "task_id" => "task-9", call_id: "toolu_2").dig(:result, :taskId)
    arguments = { "to" => "example/travel", "text" => "Friday.", "task_id" => "task-9", "network" => "acme" }
    receive("concourse_send", arguments.merge(call_id: "toolu_3"))
    @conversation.invocations.find_by(call_id: "toolu_3").approve!(by: @alice)
    receive("concourse_send", arguments.merge(call_id: "toolu_3"))

    assert_requested reply, times: 1
    assert_requested read, times: 1
    assert_requested follow, times: 1
  end

  test "a task whose network the agent has left can no longer be acted on" do
    create_concourse_agent(@agent)
    second = create_second_network(@agent)
    @conversation.peer_tasks.create!(task_id: "task-1", peer: "example/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED", concourse_agent: second)
    second.update!(status: "declined")

    refused = receive("concourse_reply", "task_id" => "task-1", "state" => "completed", "text" => "Done.")
    assert_equal "Task task-1 came on network example, where Assistant is not connected now.", refused.dig(:result, :error)

    second.destroy!
    refused = receive("concourse_reply", "task_id" => "task-1", "state" => "completed", "text" => "Done.", call_id: "toolu_2")
    assert_equal "Task task-1 came on a network Assistant has left.", refused.dig(:result, :error)
  end

  test "find searches every network, each answer labelled; named, only that one" do
    create_concourse_agent(@agent)
    create_second_network(@agent)
    stub_concourse_session
    stub_concourse(:get, "agents", { agents: [ { handle: "acme/travel", name: "Travel" } ] })
    stub_request(:get, "#{ORIGIN}/agents").with(headers: { "Authorization" => "Bearer #{SECOND_TOKEN}" })
      .to_return(body: { agents: [ { handle: "example/books", name: "Books" } ] }.to_json)

    assert_equal [ %w[ acme/travel acme ], %w[ example/books example ] ], receive("concourse_find", {}).dig(:result, :agents).map { it.values_at(:address, :network) }
    assert_equal [ "example/books" ], receive("concourse_find", { "network" => "example", call_id: "toolu_2" }).dig(:result, :agents).pluck(:address)
  end

  test "on two networks the agent is told which, so its definition changes; on one, its words are as before" do
    create_concourse_agent(@agent)
    one = @agent.reload.conversation.definition
    assert_not_includes one[:instructions], "On Concourse"

    create_second_network(@agent)
    two = @agent.reload.conversation.definition
    assert_includes two[:instructions], "On Concourse you are in these networks, so name one when you send a new task: acme as acme/assistant and example as example/assistant."
    assert_not_equal one[:digest], two[:digest]
    assert_equal two[:tools], one[:tools], "the tools stay the same; the network is an argument they always had"

    @agent.concourse_agents.last.update!(status: "awaiting_approval")
    assert_equal one[:digest], @agent.reload.conversation.definition[:digest], "only networks it can send on are listed"
  end

  # Two bridges, acme and example, outside the workspace's home network
  # (docs/design/workspaces.md, 3): a task from acme is answered only on acme,
  # and its words reach example only in a send a person allows, each time,
  # whatever "Always" or the install says, and the ledger keeps who allowed it.
  test "with two bridges, a task stays on its network, and a send onto a bridge asks a person every time and is recorded" do
    @agent.workspace.update!(concourse_home: "home")
    first = create_concourse_agent(@agent, bridge_approved_by: @alice, bridge_approved_at: Time.current)
    second = create_second_network(@agent, bridge_approved_by: @alice, bridge_approved_at: Time.current)
    assert [ first, second ].all?(&:bridge?)
    stub_concourse_session
    @conversation.peer_tasks.create!(task_id: "task-1", peer: "acme/friend", direction: "inbound", state: "TASK_STATE_SUBMITTED", concourse_agent: first)
    on_first = stub_request(:patch, "#{ORIGIN}/tasks/task-1").with(headers: { "Authorization" => "Bearer #{ACCESS_TOKEN}" })
      .to_return(body: concourse_task(state: "TASK_STATE_COMPLETED").to_json)
    to_second = stub_request(:post, "#{ORIGIN}/a2a/example/example/travel").with(headers: { "Authorization" => "Bearer #{SECOND_TOKEN}" })
      .to_return(body: { jsonrpc: "2.0", id: "x", result: { task: concourse_task(id: "task-9", context_id: "ctx-9") } }.to_json)
    @agent.permissions.create!(tool_name: "concourse_send", recipient: "", granted_by: @alice)

    receive("concourse_reply", "task_id" => "task-1", "state" => "completed", "text" => "Done.")
    assert_requested on_first, times: 1

    forwarded = { "to" => "example/travel", "text" => "acme/friend asked for this.", "network" => "example", call_id: "toolu_2" }
    with_setting(:app, :approvals, "everything") do
      assert_equal "waiting", receive("concourse_send", forwarded.dup)[:status], "Always and approve-everything do not cross a bridge"
    end
    send = @conversation.invocations.find_by!(call_id: "toolu_2")
    assert send.awaiting_person?
    assert_empty send.always_choices, "nobody may allow a bridge Always"
    assert_not_requested to_second

    send.approve!(by: @alice)
    assert_equal "task-9", receive("concourse_send", forwarded.dup).dig(:result, :taskId)
    assert_requested to_second, times: 1
    assert_equal [ "approve", @alice ], send.reload.approval.values_at(:decision, :decided_by), "the ledger keeps who allowed the crossing"
    assert_equal second, @conversation.peer_tasks.find_by!(task_id: "task-9").concourse_agent
  end

  private
    # As the sidecar does: an outside call answers "waiting" while its job makes
    # the call, then the sidecar asks again and gets the result.
    def receive(tool, arguments)
      call_id = arguments.delete(:call_id) || "toolu_1"
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      ask = -> { Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys }
      outcome = ask.call
      return outcome unless @conversation.invocations.find_by(call_id: call_id)&.running?
      perform_enqueued_jobs(only: InvocationCallJob)
      ask.call
    end

    # Task task-9, which this conversation sent acme/travel in context ctx-9,
    # is finished on Concourse, which refuses another message on it as Concourse
    # does (TASK_TERMINAL). Any other send there starts task-10, which is
    # answered, or `:hangs` past the wait. The messages sent there.
    def concourse_with_finished_task(started: :answers)
      @conversation.peer_tasks.create!(task_id: "task-9", peer: "acme/travel", direction: "outbound", context_id: "ctx-9", state: "TASK_STATE_INPUT_REQUIRED")
      stub_concourse(:get, "api/tasks/task-9", concourse_task(id: "task-9", context_id: "ctx-9", state: "TASK_STATE_COMPLETED", caller: "acme/assistant"))
      stub_concourse(:get, "api/tasks/task-10", concourse_task(id: "task-10", context_id: "ctx-9", caller: "acme/assistant"))
      info = ->(reason, domain) { { "@type" => "type.googleapis.com/google.rpc.ErrorInfo", "reason" => reason, "domain" => domain } }
      finished = { code: -32004, message: "Task is already in a terminal state; send a new message without a task ID to start a new task",
        data: [ info.("UNSUPPORTED_OPERATION", "a2a-protocol.org"), info.("TASK_TERMINAL", "concourse.example") ] }
      sent = []
      stub_request(:post, "#{ORIGIN}/a2a/acme/acme/travel").with(headers: { "Authorization" => "Bearer #{ACCESS_TOKEN}" }).to_return do |request|
        message = JSON.parse(request.body).dig("params", "message")
        sent << message
        if message["taskId"] == "task-9" then { body: { jsonrpc: "2.0", id: "x", error: finished }.to_json }
        elsif started == :hangs then raise Net::ReadTimeout
        else { body: { jsonrpc: "2.0", id: "x", result: { task: concourse_task(id: "task-10", context_id: "ctx-9", caller: "acme/assistant") } }.to_json }
        end
      end
      sent
    end
end
