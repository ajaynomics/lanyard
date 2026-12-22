require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/mcp_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

class InvocationTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActiveJob::TestHelper
  include McpTestHelper
  include PassboltTestHelper

  setup do
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent)
  end

  test "the digest is the sidecar's canonical JSON SHA-256 of the whole call" do
    # The same vector is asserted in agent/test/contract.test.mjs.
    conversation = Conversation.new(agent: Agent.new(id: 2, user_id: 1), durable_id: "3")
    digest = Invocation.digest_for(conversation, task_id: 7, call_id: "toolu_1", tool: "remember_note",
      arguments: { "key" => "greeting", "body" => "h\u00e9llo \"world\" </script>" })

    assert_equal "b5de1faf8c7e1f1e0848f2f8b54d68fbb25b2f2089dce348bfb1bc559293a978", digest
  end

  test "a week after a call finishes its result and preview go and its card says so; results read later stay" do
    call = ->(id, tool: "remember_note", state: "succeeded", arguments: {}, result: { "receipt_id" => id }) do
      @conversation.invocations.create!(task_id: "t", call_id: id, tool_name: tool, digest: id, state: state, arguments: arguments,
        result: result, preview: { "digest" => id }, updated_at: 8.days.ago)
    end
    old = call.("old")
    other_wrapped_calls = [ {}, { "name" => nil }, { "name" => "Write_document" } ].each_with_index.map do |arguments, index|
      call.("wrapped-#{index}", tool: "use_tool", arguments:)
    end
    kept = [ call.("running", state: "running"), call.("use_tool", tool: "use_tool", arguments: { "name" => "write_document" }),
      call.("write_document", tool: "write_document"), call.("edit_document", tool: "edit_document"),
      call.("location", tool: "request_phone_location"), call.("found", tool: "received_email", result: { "found_files" => [] }),
      call.("send_email", tool: "send_email", result: { "messageId" => "m@agents.example" }),
      call.("checking").tap { it.create_dispatch!(key: "k", tool_name: "send_email", state: "checking", sender: "s", fingerprint: "f") },
      call.("recent").tap { it.update!(updated_at: 6.days.ago) } ]

    Invocation.prune_results

    assert_equal [ nil, nil ], old.reload.values_at(:result, :preview)
    other_wrapped_calls.each { assert_equal [ nil, nil ], it.reload.values_at(:result, :preview), it.call_id }
    assert_equal 8.days.ago.to_date, old.updated_at.to_date
    assert_includes ApplicationController.render(partial: "invocations/invocation", locals: { invocation: old }), "Result cleared after 7 days"
    kept.each { assert_not_nil it.reload.result, it.call_id }
  end

  test "the sweep reads each result in Ruby: found-file metadata stays, its pictures and anything else go" do
    call = ->(id, result) do
      @conversation.invocations.create!(task_id: "t", call_id: id, tool_name: "remember_note", digest: id, state: "succeeded",
        result: result, preview: { "digest" => id }, updated_at: 8.days.ago)
    end
    found = { "found_files" => [ { "name" => "scan.png" } ] }
    pictured = call.("pictured", [ found, [ { "type" => "image", "data" => "AAAA" } ] ])
    plain = call.("plain", { "receipt_id" => "r" })

    Invocation.prune_results

    assert_equal found, pictured.reload.result
    assert_equal [ nil, nil ], plain.reload.values_at(:result, :preview)
  end

  test "a replayed call returns the recorded result without running again" do
    first = receive("remember_note", "key" => "plan", "body" => "one")
    @agent.memory_lines.remember("plan", "changed since")
    second = receive("remember_note", "key" => "plan", "body" => "one")

    assert_equal first, second
    assert_equal [ "one", "changed since" ], @agent.memory_lines.order(:id).pluck(:body), "the replay adds no line"
  end

  test "arguments that break the schema fail as a result the model can read" do
    outcome = receive("remember_note", "key" => "has spaces", "body" => "x", "extra" => 1)

    assert outcome[:isError]
    assert_match "Invalid arguments", outcome[:result][:error]
    assert_empty @agent.memory_lines
  end

  test "a tool the agent does not list is refused" do
    @agent.update!(tool_names: %w[ current_time ])
    outcome = receive("remember_note", "key" => "k", "body" => "b")

    assert_equal({ error: "remember_note is not one of this agent's tools." }, outcome[:result])
  end

  test "an approval waits, then runs once the person allows it" do
    @agent.memory_lines.remember("old", "x")
    assert_equal "waiting", receive("forget_note", "key" => "old")[:status]
    invocation = @conversation.invocations.sole
    assert invocation.awaiting_person?

    assert_enqueued_with(job: InvocationWakeJob, args: [ invocation ]) { invocation.approve!(by: @alice) }
    assert_equal({ status: "done", result: { forgotten: "old" }, isError: false }, receive("forget_note", "key" => "old"))
    assert_equal 0, @agent.memory_lines.current.count
    assert_raises(Invocation::Conflict) { invocation.reload.approve!(by: @alice) }
  end

  test "a card is allowed only with the kind of answer it still asks for" do
    install_sidecar_settings
    install_fake_passbolt
    @agent.create_computer!(provider: "sprites", state: "on")
    receive("ask_for_sign_in", "name" => "Library", "site" => "https://library.example/login", "why" => "To renew your books.")
    sign_in = @conversation.invocations.sole
    assert_equal :sign_in, sign_in.asks
    assert_raises(Invocation::Conflict) { sign_in.approve!(by: @alice) }
    sign_in.approve!(by: @alice, kind: :sign_in)
    assert sign_in.reload.approved?
  ensure
    remove_fake_passbolt
    remove_sidecar_settings
  end

  test "a card allowed for the version it showed is held to it, though its tool doesn't preview" do
    @agent.memory_lines.remember("old", "x")
    receive("forget_note", "key" => "old")
    card = @conversation.invocations.sole
    assert_equal :approval, card.asks
    refute card.exact_preview_approval?

    assert_raises(Invocation::StaleApproval) { card.approve!(by: @alice, version: "an older version") }
    assert card.reload.awaiting_person?
    card.approve!(by: @alice, version: Invocation::Card.new(card).version)
    assert card.reload.approved?
  end

  test "a card that asks for an approval can't be given a sign-in" do
    @agent.memory_lines.remember("old", "x")
    receive("forget_note", "key" => "old")
    approval = @conversation.invocations.sole
    assert_equal :approval, approval.asks
    assert_raises(Invocation::Conflict) { approval.approve!(by: @alice, kind: :sign_in) }
    assert approval.reload.awaiting_person?
  end

  test "answering one of two cards leaves the thread waiting on the other, and the bar above the box names it" do
    @agent.memory_lines.remember("old", "x")
    @agent.memory_lines.remember("older", "y")
    first, second = %w[ toolu_h1/toolu_a toolu_h2/toolu_b ].map.with_index do |call_id, task|
      payload = invocation_payload(@conversation, tool: "forget_note", arguments: { "key" => %w[ old older ][task] }, task_id: task, call_id: call_id)
      Invocation.receive(@conversation, task_id: task, call_id: call_id, tool: "forget_note", arguments: payload[:arguments], digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: call_id)
    end
    assert_equal "waiting", @conversation.reload.status

    streams = capture_turbo_stream_broadcasts(@conversation) { first.approve!(by: @alice) }
    assert_equal "waiting", @conversation.reload.status
    bar = streams.find { it["target"] == "needs_you_conversation_#{@conversation.id}" }
    assert_includes bar.to_html, %(href="/approvals/#{second.id}")

    second.deny!(by: @alice)
    assert_equal "idle", @conversation.reload.status, "a helper's card answered says nothing of the agent's run, which never started"
  end

  test "a declined call tells the model who declined which call, and has no effect" do
    @agent.memory_lines.remember("old", "x")
    receive("forget_note", "key" => "old")
    @conversation.invocations.sole.deny!(by: @alice)

    outcome = receive("forget_note", "key" => "old")
    assert outcome[:isError]
    assert_equal %(Alice declined forget_note {"key":"old"}.), outcome[:result][:error]
    assert_equal 1, @agent.memory_lines.current.count
  end

  test "a question's answer becomes its result" do
    receive("ask_person", "question" => "Which day?", "options" => %w[ Monday Tuesday ])
    invocation = @conversation.invocations.sole

    assert_raises(ActiveRecord::RecordInvalid) { invocation.answer!(selections: %w[ Sunday ], text: "", by: @alice) }
    invocation.reload.answer!(selections: %w[ Tuesday ], text: "", by: @alice)

    assert_equal({ status: "done", result: { selections: %w[ Tuesday ] }, isError: false },
      receive("ask_person", "question" => "Which day?", "options" => %w[ Monday Tuesday ]))
  end

  # An auth code he pasted into a card reached his agent as [masked]. The sidecar leaves an
  # ask_person result whole, as every tool's.
  test "a written answer is the result whole" do
    receive("ask_person", "question" => "The code?")
    said = "my bank password is Hunter2!x9, key sk-ant-api03-FakeExample0000MadeUp1111"
    @conversation.invocations.sole.answer!(selections: [], text: said, by: @alice)

    assert_equal({ selections: [], text: said }, receive("ask_person", "question" => "The code?")[:result])
  end

  test "an unanswered wait expires" do
    receive("forget_note", "key" => "old")
    travel Invocation::WAIT + 1.minute do
      outcome = receive("forget_note", "key" => "old")
      assert outcome[:isError]
      assert_equal "Nobody answered in time.", outcome[:result][:error]
    end
  end

  test "an outside tool asks first, runs once allowed, and a replay returns what was recorded" do
    create_mcp_server(@agent, tools: [ mcp_tool("publish", properties: { title: { type: "string" } }) ])
    stub_mcp_server(calls: { "publish" => ->(arguments) { { content: [ { type: "text", text: "published #{arguments['title']}" } ] } } })

    assert_equal "waiting", receive("mcp__wiki__publish", "title" => "Hello")[:status]
    assert_not_requested :post, MCP_URL
    @conversation.invocations.sole.approve!(by: @alice)

    assert_equal "waiting", receive("mcp__wiki__publish", "title" => "Hello")[:status], "the call runs in a job"
    call_outside
    done = { status: "done", result: { text: "published Hello" }, isError: false }
    assert_equal done, receive("mcp__wiki__publish", "title" => "Hello")
    assert_equal done, receive("mcp__wiki__publish", "title" => "Hello")
    assert_requested :post, MCP_URL, times: 3 # the handshake's two, and one call
  end

  test "a read-only outside tool runs at once, and its failure is a result the model reads" do
    create_mcp_server(@agent, tools: [ mcp_tool("search", annotations: { readOnlyHint: true }) ])
    stub_mcp_server(calls: { "search" => ->(_) { { content: [ { type: "text", text: "index offline" } ], isError: true } } })

    assert_equal "waiting", receive("mcp__wiki__search", {})[:status]
    call_outside
    outcome = receive("mcp__wiki__search", {})

    assert outcome[:isError]
    assert_equal({ error: "mcp__wiki__search failed: index offline" }, outcome[:result])
  end

  test "an outside call answers the sidecar at once, then a job makes it, records it and rings the doorbell" do
    create_mcp_server(@agent, tools: [ mcp_tool("search", annotations: { readOnlyHint: true }) ])
    stub_mcp_server(calls: { "search" => ->(_) { { content: [ { type: "text", text: "ok" } ] } } })

    waiting = nil
    assert_enqueued_with(job: InvocationCallJob) { waiting = receive("mcp__wiki__search", {}) }
    invocation = @conversation.invocations.sole
    assert_equal({ status: "waiting", key: invocation.wait_key, expiresAt: nil }, waiting)
    assert invocation.running?
    assert_not_requested :post, MCP_URL
    assert_not_equal "waiting", @conversation.reload.status, "an outside call is not waiting for the person"

    assert_enqueued_with(job: InvocationWakeJob, args: [ invocation ]) { perform_enqueued_jobs(only: InvocationCallJob) }
    assert invocation.reload.succeeded?
  end

  # A worker killed after its job began the call, perhaps after it happened,
  # before its result was saved: running it again could send a second email,
  # text or post. RUN_LIMIT counts from when the job began the call, no longer
  # from when it was queued (#238).
  test "a replay while an outside call is running waits; one its job began and then went silent past RUN_LIMIT fails as unknown and is never made again" do
    create_mcp_server(@agent, tools: [ mcp_tool("search", annotations: { readOnlyHint: true }) ])
    stub_mcp_server(calls: { "search" => ->(_) { { content: [ { type: "text", text: "ok" } ] } } })
    receive("mcp__wiki__search", {})
    invocation = @conversation.invocations.sole
    assert invocation.running?
    travel(2.minutes) { invocation.update_columns(started_at: Time.current) } # its job began, and its worker was killed
    clear_enqueued_jobs

    travel 2.minutes + Invocation::RUN_LIMIT - 1.minute do
      assert_no_enqueued_jobs(only: InvocationCallJob) { assert_equal "waiting", receive("mcp__wiki__search", {})[:status] }
    end
    travel 2.minutes + Invocation::RUN_LIMIT + 1.minute do
      lost = { status: "done", result: { error: "mcp__wiki__search: #{Invocation::LOST}" }, isError: true }
      assert_no_enqueued_jobs(only: InvocationCallJob) { assert_equal lost, receive("mcp__wiki__search", {}) }
      assert_equal lost, receive("mcp__wiki__search", {})
      InvocationCallJob.perform_now(invocation)
    end
    assert invocation.reload.failed?
    assert_not_requested :post, MCP_URL
  end

  # Until its job begins the call nothing has gone, so a busy job role is no
  # reason to give it up; it is given up only past QUEUE_LIMIT, saying so.
  test "a call whose job never began waits past RUN_LIMIT, then ends past QUEUE_LIMIT saying it was never made, and never is" do
    create_mcp_server(@agent, tools: [ mcp_tool("search", annotations: { readOnlyHint: true }) ])
    stub_mcp_server(calls: { "search" => ->(_) { { content: [ { type: "text", text: "ok" } ] } } })
    receive("mcp__wiki__search", {})
    WebMock::RequestRegistry.instance.reset!

    travel Invocation::RUN_LIMIT + 1.minute do
      assert_no_enqueued_jobs(only: InvocationCallJob) { assert_equal "waiting", receive("mcp__wiki__search", {})[:status] }
    end
    travel Invocation::QUEUE_LIMIT + 1.minute do
      never = { status: "done", result: { error: "mcp__wiki__search: #{Invocation::NEVER_STARTED}" }, isError: true }
      assert_equal never, receive("mcp__wiki__search", {})
      call_outside
      assert_equal never, receive("mcp__wiki__search", {})
    end
    assert_not_requested :post, MCP_URL
  end

  # A call claimed by code from before claimed_at, still running across the
  # deploy, may have begun: it keeps the rule it had.
  test "a call claimed before claimed_at was recorded is judged as begun: lost past RUN_LIMIT" do
    create_mcp_server(@agent, tools: [ mcp_tool("search", annotations: { readOnlyHint: true }) ])
    stub_mcp_server(calls: { "search" => ->(_) { { content: [ { type: "text", text: "ok" } ] } } })
    receive("mcp__wiki__search", {})
    @conversation.invocations.sole.update_columns(claimed_at: nil)

    travel Invocation::RUN_LIMIT + 1.minute do
      assert_equal "mcp__wiki__search: #{Invocation::LOST}", receive("mcp__wiki__search", {}).dig(:result, :error)
    end
  end

  test "an outside tool whose server was removed is refused" do
    create_mcp_server(@agent, tools: [ mcp_tool("search") ]).destroy!

    assert_equal({ error: "mcp__wiki__search is not one of this agent's tools." }, receive("mcp__wiki__search", {})[:result])
  end

  test "read_skill gives a skill's body through the ledger, without asking, only while the agent has skills" do
    assert_equal({ error: "read_skill is not one of this agent's tools." }, receive("read_skill", "name" => "trip")[:result])

    @agent.skills.create!(name: "trip", description: "Plans trips.", body: "Ask where first.")
    outcome = Invocation.receive(@conversation, **read_skill_call("trip", call_id: "toolu_2")).deep_symbolize_keys
    assert_equal({ status: "done", result: { name: "trip", content: "Ask where first." }, isError: false }, outcome)
    assert @conversation.invocations.find_by!(call_id: "toolu_2").succeeded?

    missing = Invocation.receive(@conversation, **read_skill_call("other", call_id: "toolu_3")).deep_symbolize_keys
    assert missing[:isError]
    assert_equal "There is no skill called other. The skills are: trip.", missing[:result][:error]
  end

  test "forge_live? reports a sidecar error while still returning false" do
    install_sidecar_settings
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12(\?|\z)}).to_return(status: 503, body: { category: "down" }.to_json)

    report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
      assert_not Invocation.forge_live?(@conversation, task_id: "t1", call_id: "c1", digest: "d1")
    end
    assert report.handled?
  ensure
    remove_sidecar_settings
  end

  # The cable database keeps every broadcast whether or not a page listens. A card
  # tells its thread to fetch it as the viewer, carrying no rendered HTML.
  test "a card that moves tells its thread to fetch it, and sends none of its HTML" do
    @agent.memory_lines.remember("dentist", "Dr. Lee")
    payload = invocation_payload(@conversation, tool: "forget_note", arguments: { "key" => "dentist" }, call_id: "toolu_refetch")
    streams = capture_turbo_stream_broadcasts(@conversation) do
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: "toolu_refetch", tool: "forget_note",
        arguments: payload[:arguments], digest: payload[:digest])
    end

    invocation = @conversation.invocations.find_by!(call_id: "toolu_refetch")
    routes = Rails.application.routes.url_helpers
    stream = streams.find { it["target"] == invocation.dom_target }
    assert_equal [ "refetch", invocation.dom_target, routes.conversation_invocation_path(@conversation, invocation) ],
      [ stream["action"], stream["target"], stream["src"] ]
    assert_not_includes stream.to_html, "Allow once"
    assert_not_includes stream.to_html, "dentist"
    assert_operator stream.to_html.bytesize, :<, 1.kilobyte
  end

  private
    # The job that makes a claimed outside call, as the job role would.
    def call_outside = perform_enqueued_jobs(only: InvocationCallJob)

    def read_skill_call(name, call_id:)
      payload = invocation_payload(@conversation, tool: "read_skill", arguments: { "name" => name }, call_id: call_id)
      { task_id: payload[:taskId], call_id: call_id, tool: "read_skill", arguments: payload[:arguments], digest: payload[:digest] }
    end

    def receive(tool, arguments)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end
end
