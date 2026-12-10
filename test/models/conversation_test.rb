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
    assert_match %r{<details[^>]*class="ui-reasoning"}, live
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
    assert_operator streams.sole.to_html[/_output" class="tool-call__output" data-seq="(\d+)"/, 1].to_i, :>, 7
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
    assert_equal [ "messages", live, "status_conversation_#{@conversation.id}", live ], streams.map { it["target"] }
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
    assert_equal [ "status_conversation_#{@conversation.id}" ], streams.map { it["target"] }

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
    assert_equal "Thanks", sent.third["content"]
    assert_not document.reload.changed_since_seen?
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
    card = streams.index { it["action"] == "replace" && it["target"] == Invocation.dom_target("toolu_1") }
    assert appended && card && card > appended, "the card follows its reply"
    assert_includes streams[card].to_html, "Allow once"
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

  test "an error, or a reply already recorded, leaves the failure as it is" do
    @conversation.update!(failure: "rate_limited", execution_status: "error", status: "error")
    stub_request(:get, @entries).with(query: @scope.merge(limit: "200"))
      .to_return(body: page([ entry(1, "assistant", "Earlier answer."), entry(2, "assistant", "", isError: true) ], cursor: 2).to_json)
    @conversation.sync!
    assert_equal "rate_limited", @conversation.reload.failure, "the newest reply is the failed one"
    assert_equal "error", @conversation.execution_status
  end

  private
    def entry(id, role, content, **extra) = { id: id.to_s, entryId: id, role: role, content: content, **extra }
    def page(entries, cursor:, more: false) = { entries: entries, cursor: cursor, more: more }
end
