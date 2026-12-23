require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class ConversationTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActionCable::TestHelper
  include ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    @agent = create_user.agents.sole
    @conversation = create_conversation(@agent)
    @entries = "#{SIDECAR}/v1/conversations/12/entries"
    @scope = { actorId: @agent.user_id.to_s, workspaceId: @agent.id.to_s }
  end
  teardown { remove_sidecar_settings }

  test "sync pulls every page after the cursor, records each entry once, and keeps out system entries" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "system", ""), entry(2, "user", "Hello") ], cursor: 2, more: true).to_json)
    stub_request(:get, @entries).with(query: @scope.merge(after: "2", limit: "200"))
      .to_return(body: page([ entry(3, "assistant", "Hi there", toolCalls: [ { id: "call_1", name: "current_time" } ]) ], cursor: 3).to_json)
    stub_request(:get, @entries).with(query: @scope.merge(after: "3", limit: "200")).to_return(body: page([], cursor: 3).to_json)

    @conversation.sync!
    @conversation.sync!

    assert_equal 3, @conversation.reload.last_entry_id
    assert_equal %w[ user assistant ], @conversation.messages.shown.pluck(:role)
    assert_equal [ { "id" => "call_1", "name" => "current_time" } ], @conversation.messages.find_by!(role: "assistant").tool_calls
  end

  # More pages promised under a cursor that doesn't move would be asked for
  # forever. The second ask for the same page raises in the stub, so a loop fails here rather than hangs.
  test "sync stops with StuckCursor when more is promised and the cursor doesn't move past the last one" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "user", "Hello") ], cursor: 1, more: true).to_json)
    again = stub_request(:get, @entries).with(query: @scope.merge(after: "1", limit: "200"))
      .to_return(body: page([], cursor: 1, more: true).to_json).then.to_raise(RuntimeError.new("asked again for the same page"))

    assert_raises(Conversation::StuckCursor) { @conversation.sync! }

    assert_requested again, times: 1
    assert_equal 1, @conversation.reload.last_entry_id, "what came is kept"
    assert_equal %w[ user ], @conversation.messages.shown.pluck(:role)
  end

  test "sync stops with StuckCursor when more is promised under a cursor that isn't a whole number" do
    first = stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "user", "Hello") ], cursor: "1", more: true).to_json).then.to_raise(RuntimeError.new("asked again for the same page"))

    assert_raises(Conversation::StuckCursor) { @conversation.sync! }

    assert_requested first, times: 1
    assert_nil @conversation.reload.last_entry_id
  end

  test "sync keeps what the model thought and the pictures a tool returned, and shows both" do
    jpeg = Base64.strict_encode64("\xFF\xD8\xFF fixture".b)
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(body: page([
      entry(1, "assistant", "Let me look.", thinking: "The person wants a site.", toolCalls: [ { id: "call_v", name: "visit_website" } ]),
      entry(2, "toolResult", "Visited https://example.com/", toolName: "visit_website", toolCallId: "call_v",
        images: [ { mimeType: "image/jpeg", data: jpeg }, { mimeType: "text/html", data: jpeg }, { mimeType: "image/png", data: "not base64!" } ])
    ], cursor: 2).to_json)

    @conversation.sync!

    thought, result = @conversation.messages.order(:entry_id)
    assert_equal "The person wants a site.", thought.thinking
    assert_equal 1, result.images.count
    assert_equal "image/jpeg", result.images.first.content_type
    html = ApplicationController.render(partial: "messages/message", collection: [ thought, result ], as: :message)
    assert_includes html, "Thought process"
    assert_includes html, "The person wants a site."
    assert_match %r{<img[^>]+alt="What visit website saw"}, html
  end

  test "a person's pictures come back from their committed entry, as thumbnails that open full size" do
    png = Base64.strict_encode64(Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="))
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(body: page([
      entry(1, "user", "", images: [ { mimeType: "image/png", data: png } ])
    ], cursor: 1).to_json)

    @conversation.sync!

    message = @conversation.messages.sole
    assert_equal "image/png", message.images.sole.content_type
    html = ApplicationController.render(partial: "messages/message", locals: { message: message })
    assert_match %r{<a [^>]*href="/rails/active_storage/blobs/[^"]+\?disposition=inline">\s*<img alt="Picture you sent"}, html
    assert_no_match "ui-bubble", html
  end

  test "the latest answer is the newest finished reply, not one still calling tools" do
    assert_nil @conversation.latest_answer
    @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "user", content: "Hi")
    reply = @conversation.messages.create!(entry_key: "3", entry_id: 3, role: "assistant", content: "Hello")
    @conversation.messages.create!(entry_key: "4", entry_id: 4, role: "assistant", content: "", tool_calls: [ { "id" => "c", "name" => "current_time" } ])
    assert_equal reply, @conversation.latest_answer
  end

  test "fork_into files the copy under the other agent's thread; a sidecar id already taken is a mismatch, not a guess" do
    reply = @conversation.messages.create!(entry_key: "3", entry_id: 3, role: "assistant", content: "Hello")
    other = @agent.user.start_agent("Sam's helper")
    fork = stub_request(:post, "#{SIDECAR}/v1/conversations/12/forks")
      .with(body: @scope.merge(requestId: "n-1", at: 3, into: { workspaceId: other.id.to_s, cwd: other.workdir }))
      .to_return(status: 201, body: { id: 40 }.to_json)

    @conversation.fork_into(other.conversation, at: reply, request_id: "n-1")
    assert_requested fork
    assert_equal "40", other.conversation.reload.durable_id
    assert_raises(Conversation::Mismatch) { @conversation.fork_into(other.conversation, at: reply, request_id: "n-1") }

    third = @agent.user.start_agent("Robin's helper")
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/forks").to_return(status: 201, body: { id: 12 }.to_json)
    assert_raises(Conversation::Mismatch) { @conversation.fork_into(third.conversation, at: reply, request_id: "n-2") }
    assert_nil third.conversation.reload.durable_id
  end

  test "a frame streams the thinking, closed until the person opens it, then the answer" do
    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.receive_frame(seq: 1, busy: true, tail: "", thinking: "Hmm, **maybe**", failure: nil) }
    live = streams.find { it["target"] == "live_conversation_#{@conversation.id}" }.to_html
    assert_includes live, "Thinking…"
    assert_match %r{<details[^>]*class="ui-reasoning work"}, live
    assert_no_match %r{<details[^>]*\bopen\b}, live, "the thinking stays closed while it streams"
    assert_includes live, "<strong>maybe</strong>"

    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.receive_frame(seq: 2, busy: true, tail: "The *answer*", thinking: "Hmm", failure: nil) }
    live = streams.find { it["target"] == "live_conversation_#{@conversation.id}" }.to_html
    assert_includes live, "Thought process"
    assert_includes live, "<em>answer</em>"
  end

  test "a frame that follows one sent carries only the blocks that settled since and the one being written" do
    tail = "Here's the plan:\n\n## Flights\n- Out on the 12th\n\nWant me to ho"
    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.receive_frame(seq: 8, busy: true, tail: tail, thinking: "Hmm", failure: nil, sent: { reply: "Here's the plan:\n\n## Fli".bytesize, thinking: 3 })
    end.select { it["target"].start_with?("live_") }
    assert_nil streams.find { it["target"] == "live_conversation_#{@conversation.id}" }, "not the whole reply"
    assert_equal [ [ "before", "live_reply_open_conversation_#{@conversation.id}" ], [ "replace", "live_reply_open_conversation_#{@conversation.id}" ] ],
      streams.map { [ it["action"], it["target"] ] }, "the thinking, unchanged, is not sent; the first block was"
    assert_includes streams.first.to_html, %(id="live_reply_1_conversation_#{@conversation.id}")
    assert_includes streams.first.to_html, "<h2>Flights</h2>"
    assert_includes streams.last.to_html, 'data-seq="8"'
    assert_includes streams.last.to_html, "Want me to ho"
    assert_not_includes streams.map(&:to_html).join, "Here's the plan"
  end

  test "a frame is whole when nothing was sent before it, or the reply or thinking has just begun, or what was sent is not its start" do
    whole = ->(sent, tail: "The answer", thinking: "Hmm") do
      streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.receive_frame(seq: 9, busy: true, tail: tail, thinking: thinking, failure: nil, sent: sent) }
      streams.any? { it["target"] == "live_conversation_#{@conversation.id}" }
    end
    assert whole.(nil)
    assert whole.({ reply: 0, thinking: 3 }), "the answer has just begun"
    assert whole.({ reply: 4, thinking: 3 }, thinking: ""), "a new turn, without the thinking"
    assert whole.({ reply: 99, thinking: 3 }), "more was sent than there is"
    assert whole.({ reply: 4, thinking: 3 }, tail: "Café"), "the sent bytes end inside a character"
    assert_not whole.({ reply: 4, thinking: 3 })
  end

  test "resync rebuilds the copy from nothing" do
    @conversation.messages.create!(entry_key: "9", entry_id: 9, role: "user", content: "stale")
    @conversation.update!(last_entry_id: 9)
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(body: page([ entry(1, "user", "fresh") ], cursor: 1).to_json)

    @conversation.resync!

    assert_equal [ "fresh" ], @conversation.messages.pluck(:content)
  end

  test "a new message is appended to the page as it arrives; a system entry is not shown" do
    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "system", content: "")
      @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "user", content: "Hello")
    end

    # The person's first message also takes away the suggestions of an empty conversation.
    assert_equal %w[ append remove ], streams.map { it["action"] }
    assert_includes streams.first.to_html, "Hello"
    assert_equal "empty_conversation_#{@conversation.id}", streams.last["target"]
  end

  test "a reply that failed before its first word leaves no empty bubble" do
    failed = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "")
    assert_empty ApplicationController.render(partial: "messages/message", locals: { message: failed }).strip
  end

  test "a bash call with a summary says it in its line, escaped, running, done and nested in a script" do
    call = { "id" => "call_s", "name" => "bash", "arguments" => { "command" => "git status", "summary" => "Check <b>git</b> status" } }
    reply = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "", tool_calls: [ call ])
    running = ApplicationController.render(partial: "messages/message", locals: { message: reply })
    assert_includes running, "Running bash: Check &lt;b&gt;git&lt;/b&gt; status…"
    @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "toolResult", content: "clean", tool_name: "bash", tool_call_id: "call_s")
    assert_includes ApplicationController.render(partial: "messages/message", locals: { message: reply.reload }), "Ran bash: Check &lt;b&gt;git&lt;/b&gt; status"

    nested = { "callId" => "call_c/1", "name" => "bash", "status" => "done", "output" => "ok", "arguments" => { "command" => "ls", "summary" => "List files" } }
    assert_includes ApplicationController.render(partial: "messages/live_tool_call", locals: { tool: nested }), "Ran bash: List files"
  end

  # H7: the checklist is the live view's (Sidecar::FramesController); in the thread its call and result show nothing.
  test "an update_steps call and its result show nowhere in the thread; the reply's words and other calls still do" do
    steps = { "id" => "call_s", "name" => "update_steps", "arguments" => { "steps" => [ { "title" => "Draft it", "status" => "done" } ] } }
    bash = { "id" => "call_b", "name" => "bash", "arguments" => { "command" => "ls" } }
    only = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "[tool: update_steps]", tool_calls: [ steps ])
    result = @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "toolResult", content: "Steps updated.", tool_name: "update_steps", tool_call_id: "call_s")
    both = @conversation.messages.create!(entry_key: "3", entry_id: 3, role: "assistant", content: "On it.[tool: update_steps][tool: bash]",
      tool_calls: [ steps.merge("id" => "call_t"), bash ])
    render = ->(message) { ApplicationController.render(partial: "messages/message", locals: { message: message }) }

    assert_empty render.(only).strip
    assert_empty render.(result).strip
    html = render.(both)
    assert_includes html, "On it."
    assert_includes html, "Running bash…"
    assert_not_includes html, "update steps"
    assert_not_includes html, "Draft it"
    failed = @conversation.messages.create!(entry_key: "4", entry_id: 4, role: "assistant", content: "[tool: update_steps]", tool_calls: [ steps.merge("id" => "call_u") ], error: true)
    assert_includes render.(failed), "This reply failed.", "a failed reply whose only call was the checklist still says so"
    thought = @conversation.messages.create!(entry_key: "5", entry_id: 5, role: "assistant", content: "[tool: update_steps]", thinking: "Plan the reply.",
      tool_calls: [ steps.merge("id" => "call_v") ])
    html = render.(thought)
    assert_includes html, "Plan the reply."
    assert_not_includes html, "This reply ended without any words.", "it went on to work; it did not end"
  end

  test "a sidecar tool's line shows what went in, and its result fills it in, live and on a reload" do
    call = { "id" => "call_b", "name" => "bash", "arguments" => { "command" => "ls -la" } }
    reply = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "", tool_calls: [ call ])
    running = ApplicationController.render(partial: "messages/message", locals: { message: reply })
    assert_includes running, "Running bash…"
    assert_includes running, "ls -la"

    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "toolResult", content: "total 0", tool_name: "bash", tool_call_id: "call_b")
    end
    assert_equal [ [ "replace", Invocation.dom_target("call_b"), "morph" ] ], streams.map { [ it["action"], it["target"], it["method"] ] }
    assert_includes streams.sole.to_html, "Ran bash"
    assert_includes streams.sole.to_html, "total 0"

    html = ApplicationController.render(partial: "messages/message", locals: { message: reply.reload })
    assert_includes html, "Ran bash"
    assert_not_includes html, "Running bash"
    result = ApplicationController.render(partial: "messages/message", locals: { message: @conversation.messages.find_by!(entry_key: "2") })
    assert_empty result.strip
  end

  test "a frame shows what a running sidecar tool printed, by sequence; the agent's own tools are left to their ledger rows" do
    call = { "id" => "call_b", "name" => "bash", "arguments" => { "command" => "make" } }
    reply = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "", tool_calls: [ call ])
    assert_includes ApplicationController.render(partial: "messages/message", locals: { message: reply }), %(id="#{Invocation.dom_target('call_b')}_output")

    tools = [ { "callId" => "call_b", "name" => "bash", "status" => "running", "output" => "compiling <main>\n" },
              { "callId" => "call_n", "name" => "forget_note", "status" => "running", "output" => "" } ]
    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.receive_frame(seq: 7, busy: true, tail: "", failure: nil, tools: tools) }
    output = streams.find { it["target"] == "#{Invocation.dom_target('call_b')}_output" }
    assert_equal [ "replace", "morph" ], [ output["action"], output["method"] ]
    assert_includes output.to_html, 'data-seq="7"'
    assert_includes output.to_html, "compiling &lt;main&gt;"
    assert_not streams.any? { it["target"].start_with?(Invocation.dom_target("call_n")) }

    # The result replaces it, above the frames sent before it; nothing is stored.
    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "toolResult", content: "built", tool_name: "bash", tool_call_id: "call_b")
    end
    assert_operator streams.sole.to_html[/_output" class="tool-call__output work" data-seq="(\d+)"/, 1].to_i, :>, 7
    assert_not_includes streams.sole.to_html, "compiling"
  end

  test "a script's call to a sidecar tool is listed under the script while it prints" do
    tool = { "callId" => "toolu_s/c2", "name" => "bash", "status" => "running", "output" => "line1\n" }
    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.receive_frame(seq: 9, busy: true, tail: "", failure: nil, tools: [ tool ]) }
    line = streams.find { it["action"] == "append" }
    assert_equal "#{Invocation.dom_target('toolu_s')}_calls", line["target"]
    assert_includes line.to_html, %(id="#{Invocation.dom_target('toolu_s/c2')}" class="tool-call" data-seq="9")
    assert_includes line.to_html, "Running bash…"
    assert_includes line.to_html, "line1"
  end

  test "what each reply used is in Details, not under it, and the last frame records the conversation's total, cost labelled an estimate" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(body: page([
      entry(1, "assistant", "Priced.", usage: { input: 4, output: 312, cacheRead: 1200, cacheWrite: 0, totalTokens: 1516, cost: 0.0213 }),
      entry(2, "assistant", "Unpriced.", usage: { input: 10, output: 5, cacheRead: 0, cacheWrite: 0, totalTokens: 15, cost: 0 }),
      entry(3, "user", "Thanks")
    ], cursor: 3).to_json)
    usage = { input: 14, output: 317, cacheRead: 1200, cacheWrite: 0, totalTokens: 1531, cost: { estimatedTotal: 0.0213, basis: "catalogue_price_estimate" } }
    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.receive_frame(seq: 3, busy: false, tail: "", failure: nil, usage: usage.deep_stringify_keys) }

    priced, unpriced, person = @conversation.messages.order(:entry_id)
    assert_equal({ "input" => 4, "output" => 312, "cacheRead" => 1200, "cacheWrite" => 0, "totalTokens" => 1516, "cost" => 0.0213 }, priced.usage)
    assert_nil unpriced.usage["cost"]
    assert_nil person.usage
    assert_not_includes ApplicationController.render(partial: "messages/message", locals: { message: priced }), " in · ", "a reply ends with its time alone"
    helpers = ApplicationController.helpers
    assert_equal "1,204 in · 312 out · about $0.02 at API prices", helpers.usage_line(priced.usage)
    assert_equal "10 in · 5 out", helpers.usage_line(unpriced.usage)
    assert_equal "10 in · 5 out · under $0.01 at API prices", helpers.usage_line(unpriced.usage.merge("cost" => 0.004))

    assert_equal 1531, @conversation.reload.usage["totalTokens"]
    total = streams.find { it["target"] == "status_details_conversation_#{@conversation.id}" }.to_html
    assert_includes total, "1k tokens"
    assert_includes total, "$0.02 at API prices, an estimate"
    details = Nokogiri::HTML.fragment(ApplicationController.render(partial: "conversations/status_line", locals: { conversation: @conversation })).text.squish
    assert_includes details, "Last reply #{helpers.usage_line(@conversation.latest_reply.usage)}"
  end

  test "a code mode script shows itself, and its calls to the agent's tools, approval cards included, inside its line" do
    script = { "id" => "toolu_s", "name" => "codemode", "arguments" => { "code" => "await tools.forget_note({ key: 'dentist' })" } }
    reply = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "", tool_calls: [ script ])
    html = ApplicationController.render(partial: "messages/message", locals: { message: reply })
    assert_includes html, "Running code…"
    assert_includes html, "tools.forget_note"

    arguments = { "key" => "dentist" }
    digest = Invocation.digest_for(@conversation, task_id: 31, call_id: "toolu_s/c1", tool: "forget_note", arguments: arguments)
    streams = capture_turbo_stream_broadcasts(@conversation) do
      Invocation.receive(@conversation, task_id: 31, call_id: "toolu_s/c1", tool: "forget_note", arguments: arguments, digest: digest)
    end
    # Running, then waiting for the person: each lands in the script's list, the second over the first.
    assert_equal [ "#{Invocation.dom_target('toolu_s')}_calls" ] * 2, streams.select { it["action"] == "append" }.map { it["target"] }
    card = streams.select { it["action"] == "append" }.last
    assert_includes card.to_html, "Allow forget note?"
    assert_includes ApplicationController.render(partial: "messages/message", locals: { message: reply }), "Allow forget note?"
  end

  test "a helper shows its task, its calls inside its line at any depth, and its answer as text with links" do
    helper = { "id" => "toolu_h", "name" => "subagent", "arguments" => { "task" => "Find the dentist's number." } }
    reply = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "", tool_calls: [ helper ])
    html = ApplicationController.render(partial: "messages/message", locals: { message: reply })
    assert_includes html, "Helper: Find the dentist&#39;s number."
    assert_includes html, 'data-status="running"'
    assert_includes html, "tool-call--helper"

    # The helper's own call and a call its script made both land in the helper's line.
    arguments = { "key" => "dentist" }
    %w[ toolu_h/toolu_c toolu_h/toolu_s/c1 ].each_with_index do |call_id, index|
      digest = Invocation.digest_for(@conversation, task_id: 40 + index, call_id: call_id, tool: "forget_note", arguments: arguments)
      streams = capture_turbo_stream_broadcasts(@conversation) do
        Invocation.receive(@conversation, task_id: 40 + index, call_id: call_id, tool: "forget_note", arguments: arguments, digest: digest)
      end
      assert_equal [ "#{Invocation.dom_target('toolu_h')}_calls" ], streams.select { it["action"] == "append" }.map { it["target"] }.uniq
    end
    assert_equal "toolu_h/toolu_s", Invocation.parent_call_id("toolu_h/toolu_s/c1")
    assert_nil Invocation.parent_call_id("toolu_h")

    # A running sidecar call the helper made is listed there too, while it runs, with what it was given;
    # the helper's own line says how many calls it has made.
    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.receive_frame(seq: 7, busy: true, tail: "", failure: nil,
        tools: [ { "callId" => "toolu_h", "name" => "subagent", "status" => "running", "output" => "", "count" => 3 },
                 { "callId" => "toolu_h/toolu_b", "name" => "bash", "status" => "running", "output" => "ls", "arguments" => { "command" => "ls -la" } } ])
    end
    line = streams.find { it["action"] == "append" }
    assert_equal "#{Invocation.dom_target('toolu_h')}_calls", line["target"]
    assert_includes line.to_html, "Running bash…"
    assert_includes line.to_html, "ls -la"
    assert_includes streams.find { it["target"] == "#{Invocation.dom_target('toolu_h')}_output" }.to_html, "3 calls so far"

    # Its answer keeps every call it made, settled, each with what went in and what came back,
    # and the agent's own tools as their ledger rows, in the order it made them.
    result = @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "toolResult", tool_call_id: "toolu_h", tool_name: "subagent",
      content: "It is [555-0100](https://example.com/dentist).", call_count: 3, calls: [
        { "callId" => "toolu_b", "name" => "bash", "status" => "done", "arguments" => { "command" => "ls -la" }, "output" => "notes.txt" },
        { "callId" => "toolu_c", "name" => "forget_note", "status" => "done", "arguments" => arguments },
        { "callId" => "toolu_v", "name" => "visit_website", "status" => "failed", "arguments" => { "url" => "https://example.com/x" }, "output" => "404" } ])
    html = ApplicationController.render(partial: "messages/tool_call", locals: { call: helper, result: result, invocations: @conversation.invocations.index_by(&:call_id), seq: 9 })
    assert_includes html, "Helper: Find the dentist&#39;s number. · 3 calls"
    assert_includes html, '<a href="https://example.com/dentist" target="_blank" rel="noopener noreferrer">555-0100</a>'
    assert_equal 2, html.scan("Allow forget note?").size
    assert_not_includes html, "Running bash…"
    assert_operator html.index("Ran bash"), :<, html.index("Allow forget note?")
    assert_includes html, "notes.txt"
    assert_includes html, "Failed to run visit website"
    # Above any frame that was still on its way, so a late one cannot bring a running line back.
    assert_includes html, %(id="#{Invocation.dom_target('toolu_h/toolu_b')}" class="tool-call" data-seq="9")

    stopped = Message.new(role: "toolResult", tool_call_id: "toolu_h", content: "The helper stopped without an answer (aborted).", error: true)
    assert_includes ApplicationController.render(partial: "messages/tool_call", locals: { call: helper, result: stopped }), "Helper stopped: Find the dentist"
  end

  test "a helper's answer arrives with the calls it made, kept with the message" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(body: page([
      entry(1, "toolResult", "Found it.", toolCallId: "toolu_h", toolName: "subagent", callCount: 70,
        calls: [ { "callId" => "toolu_b", "name" => "bash", "status" => "done", "arguments" => { "command" => "ls" }, "output" => "a", "extra" => "x" }, "junk" ]) ], cursor: 1).to_json)
    @conversation.sync!
    message = @conversation.messages.sole
    assert_equal 70, message.call_count
    assert_equal [ { "callId" => "toolu_b", "name" => "bash", "status" => "done", "arguments" => { "command" => "ls" }, "output" => "a" } ], message.calls
  end

  test "a web search shows its query, and its answer with clickable sources" do
    search = { "id" => "toolu_w", "name" => "web_search", "arguments" => { "query" => "rails 8.2 release" } }
    reply = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "", tool_calls: [ search ])
    assert_includes ApplicationController.render(partial: "messages/message", locals: { message: reply }), "Running web search…"

    result = @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "toolResult", tool_call_id: "toolu_w", tool_name: "web_search",
      content: "Rails 8.2 is out.\n\nSources:\n- [Rails 8.2 released](https://rubyonrails.org/2026/11/rails-8-2)\n- [Bad](javascript:alert(1))")
    html = ApplicationController.render(partial: "messages/tool_call", locals: { call: search, result: result })
    assert_includes html, "Ran web search"
    assert_includes html, "rails 8.2 release"
    assert_includes html, '<a href="https://rubyonrails.org/2026/11/rails-8-2" target="_blank" rel="noopener noreferrer">Rails 8.2 released</a>'
    assert_not_includes html, "javascript:"
  end

  test "a frame morphs the live tail and moves the status; the last frame puts the reply on the page before it clears the tail" do
    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.receive_frame(seq: 5, busy: true, tail: "Half a rep", failure: nil) }
    assert_equal "running", @conversation.status
    assert streams.any? { it["target"] == "status_conversation_#{@conversation.id}" }, "the status says the run started"
    assert_not streams.any? { it["action"] == "remove" }, "a run that starts keeps the typing dots"
    live = streams.find { it["target"] == "live_conversation_#{@conversation.id}" }
    assert_equal "morph", live["method"]
    assert_includes live.to_html, "Half a rep"
    assert_includes live.to_html, 'data-seq="5"'

    # The last frame pulls the committed reply first: appended with its live copy
    # cleared in the same breath, then the status settles, then the tail clears
    # above the last frame's sequence. No job waits.
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(body: page([ entry(1, "assistant", "Half a reply.") ], cursor: 1).to_json)
    streams = nil
    assert_no_enqueued_jobs do
      streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.receive_frame(seq: 6, busy: false, tail: "", failure: nil) }
    end
    assert_equal "idle", @conversation.status
    assert_equal [ "Half a reply." ], @conversation.messages.pluck(:content)
    live = "live_conversation_#{@conversation.id}"
    dots = ".chat__live > .ui-message:has(.ui-typing)"
    assert_equal [ "messages", live, "status_conversation_#{@conversation.id}", dots, live ], streams.map { it["target"] || it["targets"] }
    assert_includes streams.first.to_html, "Half a reply."
    assert_operator streams.last.to_html[/data-seq="(\d+)"/, 1].to_i, :>, 6
    assert_not_includes streams.last.to_html, "Half a reply."
  end

  test "when the last frame's pull fails, the tail stays and a job pulls and clears it" do
    @conversation.update!(status: "running")
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(status: 503)
    streams = nil
    assert_enqueued_with(job: ConversationSyncJob, args: [ @conversation ]) do
      streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.receive_frame(seq: 6, busy: false, tail: "", failure: nil) }
    end
    assert_equal "idle", @conversation.status
    # The tail stays for its message; the typing dots go with the status.
    assert_equal [ "status_conversation_#{@conversation.id}", ".chat__live > .ui-message:has(.ui-typing)" ], streams.map { it["target"] || it["targets"] }

    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(body: page([ entry(1, "assistant", "Done.") ], cursor: 1).to_json)
    streams = capture_turbo_stream_broadcasts(@conversation) { ConversationSyncJob.perform_now(@conversation) }
    assert_equal %w[ append replace replace ], streams.map { it["action"] }
  end

  test "a reply appended takes its live copy away at once; one that calls a tool leaves Working… there" do
    @conversation.update!(status: "running")
    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Let me look.", tool_calls: [ { "id" => "call_v", "name" => "visit_website" } ])
    end
    assert_equal [ "messages", "live_conversation_#{@conversation.id}" ], streams.map { it["target"] }
    assert_includes streams.last.to_html, "Working…"
    assert_not_includes streams.last.to_html, "Let me look."

    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.messages.create!(entry_key: "3", entry_id: 3, role: "assistant", content: "Done.")
    end
    assert_not_includes streams.last.to_html, "Working…"
  end

  test "a skill or saved prompt is expanded before it goes, and the agent keeps its name" do
    @agent.skills.create!(name: "trip", description: "Plans trips.", body: "Ask where first.")
    sent = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").with { sent << JSON.parse(it.body) }.to_return(status: 202, body: { id: 1 }.to_json)
    stub_request(:get, @entries).with(query: hash_including({})).to_return(body: page([], cursor: nil).to_json)

    @conversation.submit("/skill:trip to Lisbon", request_id: "m-1")
    @conversation.submit("/unknown stays", request_id: "m-2")

    assert_equal [ %(<skill name="trip" location="skill:trip">\nAsk where first.\n</skill>\n\nto Lisbon), "/unknown stays" ], sent.pluck("content").map { words(it) }
    assert_equal @agent.name, @conversation.reload.to_s
    assert_equal @agent.conversation.definition[:digest], sent.first.dig("definition", "digest")
  end

  test "the person's next message carries their canvas edits as a diff, once; mail does not" do
    document = @agent.documents.create!(title: "Plan").tap { it.revise("Fly Monday\nStay three nights\n", by: "agent") }
    document.revise("Fly Tuesday\nStay three nights\n", by: "person")
    sent = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").with { sent << JSON.parse(it.body) }.to_return(status: 202, body: { id: 1 }.to_json)
    stub_request(:get, @entries).with(query: hash_including({})).to_return(body: page([], cursor: nil).to_json)

    @conversation.receive("Hello", from: "maya@example.com", via: "Email", answer: "Reply with send_email.", request_id: "e-1")
    @conversation.submit("I moved the flight.", request_id: "m-1")
    @conversation.submit("Thanks", request_id: "m-2")

    assert_not_includes sent.first["content"], "document_changes"
    assert sent.second["content"].start_with?("I moved the flight.\n\n<document_changes>")
    assert_includes sent.second["content"], "-Fly Monday\n+Fly Tuesday\n Stay three nights"
    assert_equal "Thanks", words(sent.third["content"])
    assert_not_includes @agent.documents.changed_since_seen, document.reload
  end

  test "mail from anyone brings an archived thread back" do
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 1 }.to_json)
    stub_request(:get, @entries).with(query: hash_including({})).to_return(body: page([], cursor: nil).to_json)
    @conversation.archive

    @conversation.receive("Hello", from: "maya@example.com", via: "Email", answer: "Reply with send_email.", request_id: "e-1")

    assert_not @conversation.reload.archived?
  end

  # One rule for every channel, at the point they all deliver through (#85):
  # the agent's own person steers; anyone else waits in its inbox unless the
  # message can't wait. The app's own answers say how they go in themselves.
  test "a received message waits in the inbox unless it is urgent or from the agent's own person; one that says how it goes in keeps that" do
    sent = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request| sent << JSON.parse(request.body); { status: 202, body: { id: 1 }.to_json } }
    stub_request(:get, @entries).with(query: hash_including({})).to_return(body: page([], cursor: nil).to_json)

    @conversation.receive("Book the train.", from: "Maya in Trips", via: "Campfire", request_id: "r-1")
    @conversation.receive("Stop: the train is full.", from: "Maya in Trips", via: "Campfire", request_id: "r-2")
    @conversation.receive("Fare today only.", from: "maya@example.com", via: "Email", request_id: "r-3", marked_urgent: true)
    @conversation.receive("Take the bus.", from: "Alice in Trips", via: "Campfire", request_id: "r-4", from_person: true)
    @conversation.receive("Done.", from: "acme/sam", via: "Concourse mail", request_id: "r-5", when_busy: "steer")

    assert_equal %w[ followUp steer steer steer steer ], sent.pluck("whenBusy")
    assert_equal [ false, true, true, true, true ], sent.map { it["content"].include?("If this arrived while you were working") }
  end

  test "a message arriving while a card waits on the person leaves the thread waiting" do
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 1 }.to_json)
    stub_request(:get, @entries).with(query: hash_including({})).to_return(body: page([], cursor: nil).to_json)
    @conversation.invocations.create!(task_id: "7", call_id: "toolu_1", tool_name: "forget_note", arguments: {}, digest: "d", state: "awaiting_person",
      expires_at: 1.hour.from_now)
    assert_equal "waiting", @conversation.reload.status

    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.receive("Stop for now.", from: "Maya in Trips", via: "Campfire", answer: "Reply in the room.", request_id: "c-1", when_busy: "steer")
      @conversation.receive_frame(seq: 2, busy: true, tail: "", failure: nil)
    end

    assert_equal "waiting", @conversation.reload.status
    assert_not_includes streams.map { it["target"] }, "status_conversation_#{@conversation.id}", "the status never flips"

    @conversation.invocations.sole.update!(state: "denied")
    @conversation.submit("Go on.", request_id: "m-1")
    assert_equal "running", @conversation.reload.status
  end

  test "a card whose call reached Rails before its reply was pulled goes again once the reply is on the page" do
    @conversation.invocations.create!(task_id: "7", call_id: "toolu_1", tool_name: "forget_note", arguments: { "key" => "old" }, digest: "d",
      state: "awaiting_person", expires_at: 1.hour.from_now)
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "assistant", "", toolCalls: [ { id: "toolu_1", name: "forget_note", arguments: { key: "old" } } ]) ], cursor: 1).to_json)

    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.sync! }

    appended = streams.index { it["action"] == "append" && it["target"] == "messages" }
    invocation = @conversation.invocations.find_by!(call_id: "toolu_1")
    card = streams.index { it["action"] == "refetch" && it["target"] == Invocation.dom_target("toolu_1") }
    assert appended && card && card > appended, "the card follows its reply"
    assert_equal Rails.application.routes.url_helpers.conversation_invocation_path(@conversation, invocation), streams[card]["src"]
    assert_not_includes streams[card].to_html, "Allow once"
  end

  test "a steer is held by a card on the agent's own call, not by a background helper's" do
    assert_not @conversation.held_by_card?
    @conversation.invocations.create!(task_id: "7", call_id: "toolu_q", tool_name: "ask_person", arguments: { "question" => "Tea?" }, digest: "q", state: "awaiting_person")
    assert @conversation.held_by_card?, "a question holds the step until it is answered"
    @conversation.invocations.find_by!(call_id: "toolu_q").update!(state: :succeeded)

    @conversation.invocations.create!(task_id: "7", call_id: "toolu_1", tool_name: "forget_note", arguments: {}, digest: "c", state: "awaiting_person")
    assert_not @conversation.held_by_card?, "an approval of its own hands its card back to Rails when a message waits"
    @conversation.helpers.create!(call_id: "toolu_h", task: "Find a hotel.")
    @conversation.invocations.create!(task_id: "7", call_id: "toolu_h/toolu_a", tool_name: "forget_note", arguments: {}, digest: "d", state: "awaiting_person")
    assert_not @conversation.held_by_card?

    @conversation.invocations.create!(task_id: "7", call_id: "toolu_s/toolu_b", tool_name: "forget_note", arguments: {}, digest: "e", state: "awaiting_person")
    assert @conversation.held_by_card?, "a script's or a helper's in the foreground holds the step it runs in"
  end

  test "words from outside are cut to what the sidecar counts, an emoji as two" do
    assert_equal "short", Conversation.within_words_limit("short")
    ascii = "a" * Conversation::WORDS_LIMIT
    assert_equal ascii, Conversation.within_words_limit(ascii)

    cut = Conversation.within_words_limit("\u{1F600}" * Conversation::WORDS_LIMIT)
    assert cut.valid_encoding?
    assert cut.end_with?("\u{1F600}#{Conversation::CUT}"), "a cut says so"
    assert_operator cut.encode(Encoding::UTF_16LE).bytesize / 2, :<=, Conversation::WORDS_LIMIT

    odd = Conversation.within_words_limit("a#{"\u{1F600}" * Conversation::WORDS_LIMIT}")
    assert odd.valid_encoding?, "a cut through an emoji drops its half"
    assert_operator odd.encode(Encoding::UTF_16LE).bytesize / 2, :<=, Conversation::WORDS_LIMIT
  end

  test "a conversation works out its tools once, until they change" do
    tools = @conversation.tools
    assert_same tools, @conversation.tools
    assert_not_same tools, @conversation.reload.tools
  end

  test "a person's skill message shows the skill's name and their words, not the skill's text" do
    block = %(<skill name="trip" location="skill:trip">\nAsk where first.\n</skill>\n\nto Lisbon)
    stub_request(:get, @entries).with(query: hash_including({})).to_return(body: page([ entry(1, "user", block), entry(2, "user", "<skill name=\"x\">loose") ], cursor: 2).to_json)
    @conversation.sync!

    skilled, plain = @conversation.messages.order(:entry_id)
    assert_equal [ "trip", "to Lisbon", "/skill:trip to Lisbon" ], [ skilled.skill_name, skilled.skill_arguments, skilled.typed ]
    assert_nil plain.skill_name
    html = ApplicationController.render(partial: "messages/message", collection: [ skilled ], as: :message)
    assert_includes html, "Skill: trip"
    assert_includes html, "to Lisbon"
    assert_not_includes html, "Ask where first."
    assert_includes html, %(data-typed="/skill:trip to Lisbon")
  end

  test "a finished reply offers New agent from here and a Copy button with its Markdown" do
    stub_request(:get, @entries).with(query: hash_including({}))
      .to_return(body: page([ entry(1, "assistant", "**Done** <b>"), entry(2, "assistant", "", toolCalls: [ { id: "c", name: "current_time" } ]) ], cursor: 2).to_json)
    @conversation.sync!

    answer, working = @conversation.messages.order(:entry_id)
    html = ApplicationController.render(partial: "messages/message", collection: [ answer, working ], as: :message)
    assert_includes html, %(href="/agents/new?from=#{answer.id}")
    assert_not_includes html, %(href="/agents/new?from=#{working.id}")
    assert_includes html, %(data-clipboard-text-value="**Done** &lt;b&gt;")
  end

  test "a page load on a thread already idle takes no entries: only a run found ended has its reply taken" do
    @conversation.update!(status: "idle", execution_status: "idle")
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: @scope).to_return(body: { status: "done", pendingInputs: [] }.to_json)

    @conversation.refresh_status!

    assert_equal "idle", @conversation.reload.execution_status
    assert_not_requested :get, %r{\A#{@entries}}
  end

  test "a page load takes the status from the sidecar, so a lost last frame cannot leave it running" do
    @conversation.update!(status: "running", execution_status: "running")
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: @scope)
      .to_return(body: { status: "error", failure: { reason: "model_error" }, pendingInputs: [] }.to_json)

    @conversation.refresh_status!

    assert_equal "error", @conversation.status
    assert_equal "model_error", @conversation.failure
  end

  test "a page load shows an outside call the sidecar waits on as working, not as waiting for the person" do
    @conversation.update!(status: "running", execution_status: "running")
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: @scope)
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [ { id: "person:7:toolu_1", kind: "person" } ] }.to_json)
    @conversation.invocations.create!(task_id: "7", call_id: "toolu_1", tool_name: "mcp__wiki__search", arguments: {}, digest: "d", state: "running")

    @conversation.refresh_status!
    assert_equal "running", @conversation.status

    @conversation.invocations.create!(task_id: "7", call_id: "toolu_2", tool_name: "forget_note", arguments: {}, digest: "e", state: "awaiting_person",
      expires_at: 1.hour.from_now)
    @conversation.refresh_status!
    assert_equal "waiting", @conversation.status
  end

  test "a run that ended without an answer says why" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(body: page([], cursor: nil).to_json)
    @conversation.receive_frame(seq: 1, busy: false, tail: "", failure: "model_error")

    assert_equal "error", @conversation.status
    assert_equal "model_error", @conversation.failure
  end

  # A run that stopped on an error is over once a later reply comes: the
  # header must not keep saying it stopped, whether or not a card waits.
  test "a successful reply after a failed run clears the failure, and the header says so over the stream" do
    @conversation.update!(failure: "rate_limited", execution_status: "error", status: "error")
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "user", "Remind me to stretch"), entry(2, "assistant", "", isError: true),
        entry(3, "user", "Try again"), entry(4, "assistant", "Done: I'll remind you at 9:40.") ], cursor: 4).to_json)

    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.sync! }

    @conversation.reload
    assert_nil @conversation.failure
    assert_equal "idle", @conversation.execution_status
    status = streams.find { it["target"] == "status_conversation_#{@conversation.id}" }
    assert status, "the header is re-rendered"
    assert_no_match(/stopped/i, status.to_html)
  end

  test "with a card waiting, a successful reply after a failed run drops the stopped line beside it" do
    @conversation.update!(failure: "rate_limited", execution_status: "error", status: "error")
    @conversation.invocations.create!(task_id: "7", call_id: "toolu_q", tool_name: "ask_person", arguments: { "question" => "Tea?" },
      digest: "q", state: "awaiting_person", expires_at: 1.hour.from_now)
    @conversation.settle
    assert_equal "waiting", @conversation.reload.shown_status
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "assistant", "Here you go.") ], cursor: 1).to_json)

    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.sync! }

    assert_nil @conversation.reload.failure
    status = streams.find { it["target"] == "status_conversation_#{@conversation.id}" }
    assert status, "the header is re-rendered though it still says Waiting for you"
    assert_match "Waiting for you", status.to_html
    assert_no_match(/stopped/i, status.to_html)
  end

  # An error turn has no words of its own, so why it failed is kept with it: the kind (as the run's failure is
  # classed) and a short message, never shown to the owner, whose thread still says the reply failed.
  test "an error turn keeps why it failed: its kind and a short message" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "user", "Book it"), entry(2, "assistant", "", isError: true, failure: "rate_limited",
        errorMessage: "429 rate_limit_error: usage limit reached") ], cursor: 2).to_json)
    @conversation.sync!

    failed = @conversation.messages.find_by!(entry_id: 2)
    assert failed.error
    assert_equal "", failed.content
    assert_equal({ "failure" => "rate_limited", "error" => "429 rate_limit_error: usage limit reached" }, failed.usage&.slice("failure", "error"))
  end

  # So a read of production can count failed turns by what failed: the provider's error type or the transport's
  # code, its HTTP status, and the model's route, as the sidecar found them (agent/runtime.mjs guardedModels).
  test "an error turn keeps what failed: its class, status and route, each only in its shape" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "user", "Book it"),
        entry(2, "assistant", "", isError: true, failure: "model_error", errorMessage: "529 overloaded",
          errorClass: "overloaded_error", errorStatus: 529, route: "anthropic/claude-sonnet-5-5"),
        entry(3, "assistant", "", isError: true, failure: "model_error", errorMessage: "Connection error.",
          errorClass: "UND_ERR_SOCKET", route: "anthropic/claude-sonnet-5-5"),
        entry(4, "assistant", "", isError: true, failure: "model_error", errorMessage: "boom",
          errorClass: "not a class", errorStatus: "529", route: 7) ], cursor: 4).to_json)
    @conversation.sync!

    usage = ->(id) { @conversation.messages.find_by!(entry_id: id).usage.slice("class", "status", "route") }
    assert_equal({ "class" => "overloaded_error", "status" => 529, "route" => "anthropic/claude-sonnet-5-5" }, usage.(2))
    assert_equal({ "class" => "UND_ERR_SOCKET", "route" => "anthropic/claude-sonnet-5-5" }, usage.(3))
    assert_equal({}, usage.(4), "a class, status or route not of its shape is left out")
  end

  test "an error turn caps a long errorMessage at 200 characters in usage" do
    long_message = "x" * 300
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "user", "Book it"), entry(2, "assistant", "", isError: true, failure: "rate_limited",
        errorMessage: long_message) ], cursor: 2).to_json)
    @conversation.sync!

    failed = @conversation.messages.find_by!(entry_id: 2)
    assert_equal 200, failed.usage["error"].length
    assert_equal long_message.first(200), failed.usage["error"]
  end

  test "an error, or a reply already recorded, leaves the failure as it is" do
    @conversation.update!(failure: "rate_limited", execution_status: "error", status: "error")
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "assistant", "Earlier answer."), entry(2, "assistant", "", isError: true) ], cursor: 2).to_json)
    @conversation.sync!
    assert_equal "rate_limited", @conversation.reload.failure, "the newest reply is the failed one"
    assert_equal "error", @conversation.execution_status
  end

  test "waking_from_cold? reports sidecar errors to Rails.error while returning false" do
    @agent.create_computer!(provider: "sprites", state: "on")
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/computer}).to_return(status: 503, body: { error: "unavailable" }.to_json)

    report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
      assert_not @conversation.waking_from_cold?
    end
    assert report.handled
    assert_equal @conversation.id, report.context[:conversation_id]
  end

  test "sync_quietly reports sidecar and mismatch errors to Rails.error while broadcasting the flash notice" do
    stub_request(:get, @entries).with(query: hash_including({})).to_return(status: 503, body: { error: "unavailable" }.to_json)

    sidecar_report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
      @conversation.sync_quietly
    end
    assert sidecar_report.handled
    assert_equal @conversation.id, sidecar_report.context[:conversation_id]

    @conversation.define_singleton_method(:sync!) { raise Conversation::Mismatch }
    mismatch_report = assert_error_reported(Conversation::Mismatch) do
      @conversation.sync_quietly
    end
    assert mismatch_report.handled
    assert_equal @conversation.id, mismatch_report.context[:conversation_id]
  end

  # A page's refresh (ConversationSyncJob, refresh: true) that meets a deploy's swap, the socket gone for a moment
  # (Client::Unavailable), rides it out like the job's own pull (#1635): nothing reported, and the page is told it
  # shows the saved copy, as before. GlitchTip 2581, 20 Dec 11:16Z.
  test "sync_quietly rides out a sidecar not there: nothing reported, the saved copy still said" do
    stub_request(:get, @entries).with(query: hash_including({})).to_raise(Errno::ENOENT)

    streams = capture_turbo_stream_broadcasts(@conversation) { assert_no_error_reported { @conversation.sync_quietly } }
    assert_equal [ "flash" ], streams.map { it["target"] }
  end

  test "sync_quietly reports a sidecar still not there five minutes on, once; a sync that succeeds ends the gap" do
    saved, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    gone = stub_request(:get, @entries).with(query: hash_including({})).to_raise(Errno::ENOENT)
    t0 = Time.utc(2026, 12, 20, 11, 16, 0)
    travel_to(t0) { assert_no_error_reported { @conversation.sync_quietly } }
    travel_to(t0 + 6.minutes) do
      report = assert_error_reported(DurableAssistants::PiDurable::Client::Unavailable) { @conversation.sync_quietly }
      assert report.handled
    end
    travel_to(t0 + 7.minutes) { assert_no_error_reported { @conversation.sync_quietly } }

    remove_request_stub(gone)
    back = stub_request(:get, @entries).with(query: hash_including({})).to_return(body: page([], cursor: 0).to_json)
    travel_to(t0 + 8.minutes) { @conversation.sync! }
    remove_request_stub(back)
    stub_request(:get, @entries).with(query: hash_including({})).to_raise(Errno::ENOENT)
    travel_to(t0 + 1.day) { assert_no_error_reported { @conversation.sync_quietly } }
  ensure
    Rails.cache = saved
  end

  test "broadcast_held reports sidecar errors to Rails.error while returning nil" do
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/}).to_return(status: 503, body: { error: "unavailable" }.to_json)

    report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
      assert_nil @conversation.broadcast_held
    end
    assert report.handled
    assert_equal @conversation.id, report.context[:conversation_id]
  end

  test "pull reports sidecar errors before queueing ConversationSyncJob" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(status: 503, body: { error: "down" }.to_json)

    report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
      assert_enqueued_with(job: ConversationSyncJob, args: [ @conversation ]) do
        assert_equal false, @conversation.pull
      end
    end
    assert report.handled
    assert_equal @conversation.id, report.context[:conversation_id]
  end

  # GlitchTip 2582: a deploy restarting the sidecar refused a sync's pull (Client::Unavailable: nothing was sent), and
  # ConversationSyncJob pulled it seconds later. Only a gap that lasts five minutes is reported (sidecar_swap_gap_test).
  test "a pull the sidecar isn't there for is logged, not reported, and pulled by ConversationSyncJob once it is back" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_raise(Errno::ECONNREFUSED)
      .then.to_return(body: page([ entry(1, "assistant", "Done.") ], cursor: 1).to_json)
    log = StringIO.new
    Rails.logger.broadcast_to(capture = ActiveSupport::Logger.new(log))

    assert_no_error_reported do
      assert_enqueued_with(job: ConversationSyncJob, args: [ @conversation ]) { assert_equal false, @conversation.pull }
      perform_enqueued_jobs
    end
    assert_match(/Conversation #{@conversation.id}: pull failed, the sidecar isn't there \(DurableAssistants::PiDurable::Client::Unavailable\)/, log.string)
    assert_equal "Done.", @conversation.messages.sole.content
  ensure
    Rails.logger.stop_broadcasting_to(capture) if capture
  end

  test "a sidecar still not there when ConversationSyncJob runs is logged, not tried again on a clock: the next ping pulls it" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_raise(Errno::ECONNREFUSED)

    assert_no_error_reported do
      assert_equal false, @conversation.pull
      perform_enqueued_jobs(only: ConversationSyncJob)
    end
    assert_no_enqueued_jobs only: ConversationSyncJob
    assert_requested :get, @entries, query: @scope.merge(limit: "200"), times: 2 # the pull, then the job once
  end

  test "pull reports at once a sidecar that answered with an error or never answered" do
    [ { status: 500 }, Net::ReadTimeout ].each do |failure|
      stub = stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      failure.is_a?(Hash) ? stub.to_return(**failure) : stub.to_raise(failure)

      report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
        assert_enqueued_with(job: ConversationSyncJob, args: [ @conversation ]) { assert_equal false, @conversation.pull }
      end
      assert report.handled, failure.inspect
      assert_not_kind_of DurableAssistants::PiDurable::Client::Unavailable, report.error
      clear_enqueued_jobs
    end
  end

  test "sync reports invalid base64 images instead of dropping them silently" do
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200")).to_return(body: page([
      entry(1, "toolResult", "Shot", toolName: "visit_website", toolCallId: "call_img",
        images: [ { mimeType: "image/png", data: "not base64!" } ])
    ], cursor: 1).to_json)

    report = assert_error_reported(ArgumentError) { @conversation.sync! }
    assert report.handled
    assert_equal({ conversation_id: @conversation.id }, report.context.except(:rails, :job))
    assert_empty @conversation.messages.sole.images
  end

  # An agent's deletion leaves no file of hers in storage.
  test "destroying an agent purges the files on its messages and held sends, and keeps a file someone else still has" do
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/helper_cancellations").to_return(body: { cancelled: true, count: 0, tools: [] }.to_json)
    stub_request(:delete, "#{SIDECAR}/v1/conversations/12").with(query: @scope).to_return(status: 202, body: { forgetting: true }.to_json) # ConversationForgetJob (#1538)
    blob = ->(name) { ActiveStorage::Blob.create_and_upload!(io: StringIO.new("bytes of #{name}"), filename: name) }
    message = @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "user", content: "Look")
    message.images.attach(picture = blob.("dot.png"))
    message.files.attach(notes = blob.("notes.txt"))
    # The same picture, still on another person's agent's message.
    other = create_conversation(create_user(name: "Bea").agents.sole, durable_id: "13")
    kept = other.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Mine too")
    kept.images.attach(shared = blob.("shared.png"))
    message.images.attach(shared)
    # The held send's id is the kept message's, as ids from two tables can be (Train #44' SQLite rerun, 18 Dec): only the
    # agent's own records' attachments are asked for, never another record of either type that shares an id.
    submission = @conversation.submissions.create!(id: kept.id, request_id: "held-1", input_digest: "d", payload_digest: "d", definition_digest: "d")
    submission.files.attach(held = blob.("held.pdf"))
    stored = [ picture, notes, held, shared ].map(&:key)
    assert stored.all? { ActiveStorage::Blob.service.exist?(it) }, "each file is in storage to start with"

    perform_enqueued_jobs { @agent.destroy! }

    assert_not ActiveStorage::Attachment.where(record: message).or(ActiveStorage::Attachment.where(record: submission)).exists? # tenancy-ok: proves the agent's attachments went
    assert ActiveStorage::Attachment.where(record: kept).exists?, "the kept message keeps its picture" # tenancy-ok: the other person's record
    assert_equal [ shared.id ], ActiveStorage::Blob.where(id: [ picture, notes, held, shared ].map(&:id)).pluck(:id) # tenancy-ok: proves only the shared file is kept
    assert_equal [ false, false, false, true ], stored.map { ActiveStorage::Blob.service.exist?(it) }
  ensure
    ActiveStorage::Blob.service.delete(shared.key) if shared
  end

  private
    def entry(id, role, content, **extra) = { id: id.to_s, entryId: id, role: role, content: content, **extra }
    def page(entries, cursor:, more: false) = { entries: entries, cursor: cursor, more: more }
end

class ConversationDestroyHelperLockingTest < ActiveSupport::TestCase
  include AgentTestHelper

  self.use_transactional_tests = false

  setup do
    install_sidecar_settings
    @probe = create_user(name: "Helper Probe", email: "helper-probe@example.test")
    @alice = create_user(name: "Helper Alice", email: "helper-alice@example.test")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent, durable_id: "12")
  end

  teardown do
    if @conversation && (reloaded = Conversation.find_by(id: @conversation.id)) # tenancy-ok: test cleanup for non-transactional test
      reloaded.destroy!
    end
    if @agent && (reloaded = Agent.find_by(id: @agent.id)) # tenancy-ok: test cleanup for non-transactional test
      reloaded.destroy!
    end
    User.find_by(id: @alice.id)&.destroy! if @alice # tenancy-ok: test cleanup for non-transactional test
    User.find_by(id: @probe.id)&.destroy! if @probe # tenancy-ok: test cleanup for non-transactional test
    remove_sidecar_settings
  end

  test "destroying a conversation cancels running helpers after commit outside any database lock" do
    helper = @conversation.helpers.create!(call_id: "toolu_h1", task: "Look around.")
    probes = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/helper_cancellations").to_return do
      probes << probe_lock
      { body: { cancelled: true, count: 0, tools: [] }.to_json }
    end

    @conversation.destroy!

    assert_equal [ { open_tx: false, sqlite_busy: nil } ], probes
    assert_not Conversation.exists?(@conversation.id) # tenancy-ok: proves conversation was deleted
    assert_not Helper.exists?(helper.id) # tenancy-ok: proves helper was deleted
  end

  test "destroying an agent cancels running helpers after commit outside any database lock" do
    helper = @conversation.helpers.create!(call_id: "toolu_h2", task: "Look around.")
    probes = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/helper_cancellations").to_return do
      probes << probe_lock
      { body: { cancelled: true, count: 0, tools: [] }.to_json }
    end

    @agent.destroy!

    assert_equal [ { open_tx: false, sqlite_busy: nil } ], probes
    assert_not Agent.exists?(@agent.id) # tenancy-ok: proves agent was deleted
    assert_not Helper.exists?(helper.id) # tenancy-ok: proves helper was deleted
  end

  test "a helper cancellation failure after destroy commits logs loudly and does not undo the destroy" do
    helper = @conversation.helpers.create!(call_id: "toolu_h3", task: "Look around.")
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/helper_cancellations")
      .to_return(status: 503, body: { error: "unavailable" }.to_json)

    log = StringIO.new
    capture = ActiveSupport::Logger.new(log).tap { it.level = :error }
    Rails.logger.broadcast_to(capture)

    @conversation.destroy!

    assert_not Conversation.exists?(@conversation.id) # tenancy-ok: proves destroy committed despite 503
    assert_not Helper.exists?(helper.id) # tenancy-ok: proves helper deleted despite 503
    assert_includes log.string, "Helper #{helper.id} not stopped:"
  ensure
    Rails.logger.stop_broadcasting_to(capture) if capture
  end

  private
    def probe_lock
      open_tx = ActiveRecord::Base.connection.transaction_open?
      sqlite_busy = nil
      if ActiveRecord::Base.connection_db_config.adapter == "sqlite3"
        db = SQLite3::Database.new(ActiveRecord::Base.connection_db_config.database)
        db.busy_timeout = 0
        db.execute("BEGIN IMMEDIATE")
        db.execute("UPDATE users SET updated_at = CURRENT_TIMESTAMP WHERE id = ?", [ @probe.id ])
        db.execute("COMMIT")
      end
      { open_tx: open_tx, sqlite_busy: sqlite_busy }
    rescue SQLite3::BusyException => error
      { open_tx: open_tx, sqlite_busy: error.message }
    ensure
      db&.close
    end
end
