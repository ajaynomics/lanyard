require "test_helper"
require_relative "../test_helpers/push_test_helper"
require_relative "../test_helpers/agent_test_helper"

class ConversationsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper
  include ActionCable::TestHelper
  include PushTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
  end
  teardown { remove_sidecar_settings }

  test "the page's sync job admits the thread the first time, with the agent's scope and the sidecar token, and never again" do
    thread = @agent.conversation
    admission = stub_request(:post, "#{SIDECAR}/v1/conversations")
      .with(headers: { "Authorization" => "Bearer #{SIDECAR_TOKEN}" },
            body: { requestId: "thread", actorId: @agent.user_id.to_s, workspaceId: @agent.id.to_s })
      .to_return(status: 201, body: { id: 12 }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(status: 503, body: { error: "not_ready" }.to_json)

    2.times do
      get conversation_path(thread)
      ConversationSyncJob.perform_now(thread, refresh: true)
    end

    assert_response :ok
    assert_requested admission, times: 1
    assert_equal "12", thread.reload.durable_id
  end

  test "a sidecar conversation already filed under another of the agent's conversations is refused, not guessed" do
    thread = @agent.conversation
    @agent.conversations.create!(parent: thread, root: thread, request_id: "branch", durable_id: "12")
    stub_request(:post, "#{SIDECAR}/v1/conversations").to_return(status: 201, body: { id: 12 }.to_json)

    get conversation_path(thread)
    ConversationSyncJob.perform_now(thread, refresh: true)

    assert_response :ok
    assert_nil thread.reload.durable_id
  end

  test "the list is every one of the person's agents, by its thread, not its branches" do
    choose_the_list
    lisbon = create_conversation(@agent)
    name_agent(lisbon.agent, "Lisbon trip")
    @agent.conversations.create!(parent: lisbon, root: lisbon, request_id: "b", durable_id: "13", title: "A branch")
    other = create_conversation(@agent, durable_id: "14")
    name_agent(other.agent, "Groceries")

    get conversations_path

    assert_select "#conversations .conversation-row__name", text: "Lisbon trip"
    assert_select "#conversations .conversation-row__name", text: "Groceries"
    assert_select "#conversations .conversation-row__name", text: "A branch", count: 0
  end

  test "the signed-in list and thread keep the newest words past blank and tool-only legacy replies" do
    choose_the_list
    conversation = create_conversation(@agent)
    conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Your plan is ready.")
    blank = conversation.messages.create!(entry_key: "2", entry_id: 2, role: "assistant", content: " \t\n")
    tool_only = conversation.messages.create!(entry_key: "3", entry_id: 3, role: "assistant", content: "[tool: read]",
      tool_calls: [ { "id" => "call_3", "name" => "read", "arguments" => {} } ])
    # From before the marks and sealing: plaintext, unmarked.
    [ blank, tool_only ].each { Message.where(id: it.id).update_all([ "content = ?, list_preview = NULL", it.content ]) }

    row = "#row_conversation_#{conversation.id} .conversation-row__preview"
    get conversations_path
    assert_response :ok
    assert_select row, text: "Your plan is ready."

    get conversation_path(conversation)
    assert_response :ok
    assert_select "#messages .ui-markdown", text: "Your plan is ready."

    get conversations_path
    assert_response :ok
    assert_select row, text: "Your plan is ready."
  end

  # A web Sign out leaves Turbo, to follow the provider's sign-out on another site; the phone app's stays in it, as its Settings one does.
  test "the thread's Sign out leaves Turbo on the web and stays in it in the phone app" do
    choose_the_list
    conversation = create_conversation(@agent)

    get conversation_path(conversation)
    assert_select ".chat-sidebar__account button[data-turbo='false']", text: "Sign out"

    get conversation_path(conversation), headers: { "User-Agent" => "Hotwire Native iOS; Turbo Native iOS; bridge-components: [button]" }
    assert_select ".chat-sidebar__account button[data-turbo='true']", text: "Sign out"
  end

  test "another person's agent and conversations are not found" do
    mallory = create_user(name: "Mallory")
    theirs = create_conversation(mallory.agents.sole, durable_id: "99")

    get conversation_path(theirs)
    assert_response :not_found
    get agent_path(mallory.agents.sole)
    assert_response :not_found
    get conversations_path
    assert_select "a[href=?]", conversation_path(theirs), count: 0
  end

  test "a message carries the agent's current definition, and the person who wrote it" do
    conversation = create_conversation(@agent)
    digest = @agent.conversation.definition[:digest]
    stub = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
      .with { |request| JSON.parse(request.body).values_at("content", "requestId").then { [ words(it[0]), it[1] ] } == [ "Hello there", "m-1" ] &&
              JSON.parse(request.body)["definition"]["digest"] == digest &&
              JSON.parse(request.body)["author"] == { "userId" => @agent.user_id.to_s } }
      .to_return(status: 202, body: { id: 1 }.to_json)

    post conversation_submissions_path(conversation), params: { content: "Hello there", request_id: "m-1" }

    assert_requested stub
    assert_equal "Assistant", conversation.reload.to_s
    assert_equal @agent.conversation.definition[:digest], conversation.definition_digest
  end

  # A first message the sidecar didn't answer goes again by itself under its own id (ConversationDeliveryJob), once.
  test "a message the sidecar doesn't answer at first goes again by itself, under its id, and starts its turn" do
    conversation = create_conversation(@agent)
    sent = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
      .with { JSON.parse(it.body)["requestId"] == "m-7" }
      .to_timeout.then.to_return(status: 202, body: { id: 7 }.to_json)

    post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-7" }

    assert_redirected_to conversation_page_path(conversation)
    assert_nil flash[:alert]
    perform_enqueued_jobs(only: ConversationDeliveryJob)
    assert_requested sent, times: 2
    assert conversation.submissions.sole.accepted_at, "the turn started"
  end

  # Once its tries are spent, the message itself says so, under it, leaving the thread running.
  test "a message the sidecar never answers, try after try, says under it that it didn't go" do
    conversation = create_conversation(@agent)
    sent = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_timeout

    post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-8" }
    5.times { perform_enqueued_jobs(only: ConversationDeliveryJob) }

    assert_requested sent, times: 6
    assert_no_enqueued_jobs only: ConversationDeliveryJob
    conversation.reload
    assert_not_equal "error", conversation.execution_status
    assert_nil conversation.failure
    assert_nil conversation.submissions.sole.accepted_at
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(status: 503, body: { error: "not_ready" }.to_json)
    get conversation_path(conversation)
    assert_select ".message--unsent" do
      assert_select ".ui-bubble__text", "Hello"
      assert_select ".message__unsent", "The agent couldn’t be reached. Send your message again in a few minutes."
    end
  end

  test "a message taken before its tries run out is never marked failed, shown unsent or notified" do
    subscribe(@agent.workspace.owner)
    conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_timeout
    post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-t" }
    loaded = conversation.submissions.sole
    conversation.submissions.update_all(accepted_at: Time.current, receipt: { id: 7 })

    updates = capture_turbo_stream_broadcasts(conversation) { loaded.unreachable }

    assert_nil conversation.submissions.sole.failed_at
    assert_empty updates.flat_map { it.css(".message--unsent") }
    assert_empty enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(status: 503, body: { error: "not_ready" }.to_json)
    get conversation_path(conversation)
    assert_select ".message--unsent", count: 0
  end

  test "a message that never went stops being said once a later one goes, and doesn't come back with the next to fail" do
    conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").with { JSON.parse(it.body)["requestId"] != "m-later" }.to_timeout
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").with { JSON.parse(it.body)["requestId"] == "m-later" }
      .to_return(status: 202, body: { id: 9 }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(status: 503, body: { error: "not_ready" }.to_json)
    post conversation_submissions_path(conversation), params: { content: "First", request_id: "m-first" }
    5.times { perform_enqueued_jobs(only: ConversationDeliveryJob) }
    get conversation_path(conversation)
    assert_select ".message--unsent .ui-bubble__text", "First"

    updates = capture_turbo_stream_broadcasts(conversation) do
      post conversation_submissions_path(conversation), params: { content: "Later", request_id: "m-later" }
    end

    unsent = updates.select { it["target"] == dom_id(conversation, :unsent) }
    assert_not_empty unsent, "the open page hears the line go"
    assert_empty unsent.last.css(".message--unsent")
    get conversation_path(conversation)
    assert_select ".message--unsent", count: 0

    post conversation_submissions_path(conversation), params: { content: "Last", request_id: "m-last" }
    updates = capture_turbo_stream_broadcasts(conversation) { 5.times { perform_enqueued_jobs(only: ConversationDeliveryJob) } }
    assert_equal [ "Last" ], updates.last.css(".message--unsent .ui-bubble__text").map(&:text)
    get conversation_path(conversation)
    assert_equal [ "Last" ], css_select(".message--unsent .ui-bubble__text").map(&:text)
  end

  test "a message said not to have gone, whose words then come back from the sidecar under its id, stops being said" do
    conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_timeout
    post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-late" }
    5.times { perform_enqueued_jobs(only: ConversationDeliveryJob) }
    assert conversation.submissions.sole.failed_at
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "user", content: "Hello", requestId: "m-late" } ], cursor: 1, more: false }.to_json)

    updates = capture_turbo_stream_broadcasts(conversation) { ConversationSyncJob.perform_now(conversation, refresh: true) }

    assert_nil conversation.submissions.sole.failed_at
    unsent = updates.select { it["target"] == dom_id(conversation, :unsent) }
    assert_not_empty unsent, "the open page hears the line go"
    assert_empty unsent.last.css(".message--unsent")
    get conversation_path(conversation)
    assert_select ".message--unsent", count: 0
    assert_select ".ui-bubble", text: "Hello", count: 1
  end

  test "a message whose words came back from the sidecar before its tries ran out is never said not to have gone" do
    subscribe(@agent.workspace.owner)
    conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_timeout
    post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-early" }
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "user", content: "Hello", requestId: "m-early" } ], cursor: 1, more: false }.to_json)
    ConversationSyncJob.perform_now(conversation, refresh: true)

    updates = capture_turbo_stream_broadcasts(conversation) { 5.times { perform_enqueued_jobs(only: ConversationDeliveryJob) } }

    assert_nil conversation.submissions.sole.failed_at
    assert_empty updates.flat_map { it.css(".message--unsent") }
    assert_empty enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }
    get conversation_path(conversation)
    assert_select ".message--unsent", count: 0
  end

  test "a message said not to have gone, then taken under its id, stops being said" do
    conversation = create_conversation(@agent)
    sent = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_timeout
    post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-again" }
    5.times { perform_enqueued_jobs(only: ConversationDeliveryJob) }
    submission = conversation.submissions.sole
    assert submission.failed_at
    remove_request_stub(sent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 7 }.to_json)

    updates = capture_turbo_stream_broadcasts(conversation) { submission.deliver }

    assert_nil submission.reload.failed_at
    assert submission.accepted_at
    unsent = updates.select { it["target"] == dom_id(conversation, :unsent) }
    assert_not_empty unsent, "the open page hears the line go"
    assert_empty unsent.last.css(".message--unsent")
  end

  test "a message the sidecar never answers leaves the turn another message started running" do
    conversation = create_conversation(@agent)
    conversation.submissions.create!(request_id: "m-a", input_digest: "d", payload_digest: "d", definition_digest: "d",
      durable_id: "12", accepted_at: Time.current)
    conversation.update!(execution_status: "running")
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_timeout

    post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-b" }
    5.times { perform_enqueued_jobs(only: ConversationDeliveryJob) }

    conversation.reload
    assert_equal "running", conversation.execution_status
    assert_nil conversation.failure
  end

  test "on a self-serve install, a message that never went says so under it in the self-serve lines, after a fresh load too" do
    install_push_settings
    @agent.workspace.update!(self_serve: true)
    @agent.update!(name: "Iris")
    subscribe(@agent.workspace.owner)
    conversation = create_conversation(@agent)
    conversation.update!(execution_status: "running")
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_timeout
    post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-c" }
    support = DurableAssistants.config(:app, :support_address)
    line = "Iris didn’t get this message. Send it again in a few minutes. If it still fails, write to #{support}."

    updates = capture_turbo_stream_broadcasts(conversation) { 5.times { perform_enqueued_jobs(only: ConversationDeliveryJob) } }

    assert_equal [ line ], updates.flat_map { it.css(".message--unsent .message__unsent").map(&:text) }
    assert updates.any? { it.at_css(".message--unsent .message__unsent a[href='mailto:#{support}']") }
    notices = enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }.map { ActiveJob::Arguments.deserialize(it["arguments"]).last }
    assert_equal [ line ], notices.map { it[:body] }
    assert_equal "running", conversation.reload.execution_status
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(status: 503, body: { error: "not_ready" }.to_json)
    get conversation_path(conversation)
    assert_select ".message--unsent .message__unsent", line
    assert_select ".message--unsent .message__unsent a[href='mailto:#{support}']", support
  ensure
    remove_push_settings
  end

  # The old container, stopping in a deploy, answers 503 not_ready and passes nothing on (bin/agent-container): the
  # sidecar not there (Client::Unavailable). A page's send then goes again by itself under its id, as with a missing
  # socket: nothing is reported, and no error is said (after #1635).
  test "a page's send while the old sidecar says it isn't ready goes again by itself, unreported, and starts its turn" do
    conversation = create_conversation(@agent)
    sent = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions")
      .with { JSON.parse(it.body)["requestId"] == "m-2" }
      .to_return(status: 503, body: { error: "not_ready" }.to_json).then.to_return(status: 202, body: { id: 2 }.to_json)

    assert_no_error_reported do
      post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-2" }
    end

    assert_redirected_to conversation_page_path(conversation)
    assert_nil flash[:alert]
    perform_enqueued_jobs(only: ConversationDeliveryJob)
    assert_requested sent, times: 2
    assert conversation.submissions.sole.accepted_at, "the turn started"
  end

  # Any other 503 is the sidecar's own refusal, not a gap: it is reported and said at once.
  test "a sidecar's other 503 is reported and said at once, not sent again" do
    conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 503, body: { error: "computer_unavailable" }.to_json)

    report = assert_error_reported(RuntimeError) do
      post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-4" }
    end

    assert_equal "Sidecar unavailable (DurableAssistants::PiDurable::Client::Error)", report.error.message
    assert_equal [ 503, "computer_unavailable" ], report.context.values_at(:status, :category)
    assert_no_enqueued_jobs only: ConversationDeliveryJob
    assert_redirected_to root_path
  end

  # A page's send to a sidecar not there goes again by itself (SubmissionsController), so the caller that meets
  # agent_unavailable is the JSON one: it reports Unavailable and answers 503 with the usual words.
  test "a sidecar not there, as in a deploy, is still reported, as Unavailable, with the same 503 and words" do
    conversation = create_conversation(@agent)
    [ Errno::ENOENT, Errno::ECONNREFUSED ].each_with_index do |gone, n|
      stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_raise(gone)

      reports = capture_error_reports { post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-gone-#{n}" }, as: :json }

      report = reports.find { it.error.message.start_with?("Sidecar unavailable") }
      assert report, "agent_unavailable reported nothing: #{reports.map { it.error.class }}"
      assert report.handled
      assert_equal "Sidecar unavailable (DurableAssistants::PiDurable::Client::Unavailable)", report.error.message
      assert_equal 503, report.context[:status]
      assert_response :service_unavailable
      assert_equal [ "agent_unavailable", "The agent couldn’t be reached. Send your message again in a few minutes." ],
        response.parsed_body.values_at("error", "message")
    end
  end

  # A sidecar that failed outright (a 500, not a gap that goes again by itself) is said; on a self-serve install, in
  # its lines.
  test "on a self-serve install, a sidecar that failed is said in the self-serve lines" do
    @agent.workspace.update!(self_serve: true)
    @agent.update!(name: "Iris")
    conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 500)

    post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "m-3" }

    follow_redirect!
    assert_equal "Iris didn’t get this message. Send it again in a few minutes. If it still fails, write to #{DurableAssistants.config(:app, :support_address)}.", flash[:alert]
  end

  test "a person approves a waiting call and the sidecar's doorbell is rung after commit" do
    conversation = create_conversation(@agent)
    @agent.memory_lines.remember("old", "x")
    payload = invocation_payload(conversation, tool: "forget_note", arguments: { "key" => "old" })
    Invocation.receive(conversation, task_id: 7, call_id: "toolu_1", tool: "forget_note", arguments: { "key" => "old" }, digest: payload[:digest])
    invocation = conversation.invocations.sole
    wake = stub_request(:post, "#{SIDECAR}/v1/conversations/12/wakes")
      .with(body: hash_including(key: "7:toolu_1")).to_return(status: 200, body: { rung: true }.to_json)

    perform_enqueued_jobs do
      post conversation_invocation_approval_path(conversation, invocation), params: { decision: "approve" }
    end

    assert_redirected_to conversation_path(conversation)
    assert invocation.reload.approved?
    assert_equal @agent.user, invocation.approval.decided_by
    assert_requested wake
  end

  test "a request is decided only by its own kind of answer: a question is not approved, an approval is not answered" do
    conversation = create_conversation(@agent)
    question = { "question" => "Which day?", "options" => %w[ Monday Tuesday ] }
    Invocation.receive(conversation, task_id: 7, call_id: "toolu_1", tool: "ask_person", arguments: question,
      digest: invocation_payload(conversation, tool: "ask_person", arguments: question)[:digest])
    asked = conversation.invocations.find_by!(call_id: "toolu_1")
    Invocation.receive(conversation, task_id: 7, call_id: "toolu_2", tool: "forget_note", arguments: { "key" => "old" },
      digest: invocation_payload(conversation, tool: "forget_note", arguments: { "key" => "old" }, call_id: "toolu_2")[:digest])
    approval = conversation.invocations.find_by!(call_id: "toolu_2")

    post conversation_invocation_approval_path(conversation, asked), params: { decision: "approve" }
    assert_equal "That request has already been answered or has expired.", flash[:alert]
    post conversation_invocation_answer_path(conversation, approval), params: { answer: { text: "yes" } }
    assert_equal "That request has already been answered or has expired.", flash[:alert]
    assert asked.reload.awaiting_person?
    assert approval.reload.awaiting_person?
  end

  test "the page's sync job pulls and broadcasts messages and the call waiting for the person" do
    conversation = create_conversation(@agent)
    payload = invocation_payload(conversation, tool: "forget_note", arguments: { "key" => "old" }, call_id: "call_9")
    Invocation.receive(conversation, task_id: 7, call_id: "call_9", tool: "forget_note", arguments: { "key" => "old" }, digest: payload[:digest])
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [
        { id: "1", entryId: 1, role: "user", content: "Forget the old note" },
        { id: "2", entryId: 2, role: "assistant", content: "Sure.[tool: forget_note]", toolCalls: [ { id: "call_9", name: "forget_note" } ] }
      ], cursor: 2, more: false }.to_json)

    get conversation_path(conversation)
    assert_response :ok
    assert_select ".ui-bubble", text: "Forget the old note", count: 0

    updates = capture_turbo_stream_broadcasts(conversation) { ConversationSyncJob.perform_now(conversation, refresh: true) }
    assert updates.any? { it["target"] == "messages" && it.text.include?("Forget the old note") }
    invocation = conversation.invocations.find_by!(call_id: "call_9")
    signal = updates.find { it["action"] == "refetch" && it["target"] == Invocation.dom_target("call_9") }
    assert_equal conversation_invocation_path(conversation, invocation), signal&.[]("src")
    assert_not_includes signal.to_html, "Allow forget note?"

    get signal["src"], headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_response :ok
    assert_select "turbo-stream[action=replace][target=?]", Invocation.dom_target("call_9"), text: /Allow forget note\?/

    get conversation_path(conversation)
    assert_select ".ui-message[data-role=assistant] .ui-markdown", "Sure."
    assert_select "#status_conversation_#{conversation.id}[data-status=waiting]"
  end

  test "the thread reads as Messages: the person's words in the accent, the agent's grey, each turn with its time" do
    conversation = create_conversation(@agent)
    start = 3.hours.ago
    [ [ "user", "Morning", start ], [ "assistant", "Hello.", start + 1.minute ],
      [ "user", "Still there?", start + 2.hours ], [ "assistant", "Yes.", start + 2.hours + 1.minute ] ].each.with_index(1) do |(role, content, at), index|
      conversation.messages.create!(entry_key: index.to_s, entry_id: index, role: role, content: content, created_at: at)
    end
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_timeout

    get conversation_path(conversation)

    assert_select "head style[data-turbo-track=dynamic]", text: "html:root { --accent-hue: 255; }"
    assert_select "#messages .ui-message[data-role=user] .ui-bubble[data-variant=primary]", count: 2
    assert_select "#messages .ui-message[data-role=assistant] .ui-bubble[data-variant=secondary] .ui-markdown", count: 2
    assert_equal [ start, start + 1.minute, start + 2.hours, start + 2.hours + 1.minute ].map { it.iso8601 },
      css_select("#messages .ui-message[data-at]").map { it["data-at"] }, "each turn says when, for thread-times to write in the reader's zone"
    assert_select "#messages .ui-message time.message__time", count: 4
  end

  test "a broadcast turn says when it was made" do
    conversation = create_conversation(@agent)
    reply = conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Hello.", created_at: Time.utc(2026, 11, 9, 14, 5))

    html = ApplicationController.render(partial: "messages/message", locals: { message: reply })
    assert_match 'data-at="2026-11-09T14:05:00Z"', html
    assert_match '<time class="message__time" datetime="2026-11-09T14:05:00Z">', html
  end

  test "opening a conversation shows the saved copy and leaves the sidecar until the page listens" do
    conversation = create_conversation(@agent)
    conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Saved earlier")
    entries = stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_timeout

    get conversation_path(conversation)

    assert_response :ok
    assert_select ".ui-bubble", "Saved earlier"
    assert_not_requested entries
    assert_no_enqueued_jobs only: ConversationSyncJob
  end

  test "an unreachable sidecar is still said on the open page, which keeps the saved copy" do
    conversation = create_conversation(@agent)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_timeout

    updates = capture_turbo_stream_broadcasts(conversation) { ConversationSyncJob.perform_now(conversation, refresh: true) }

    assert updates.any? { it["target"] == "flash" && it.at_css(".flash[role=alert]")&.text&.include?("The agent couldn’t be reached. Here’s everything saved so far.") }
  end

  test "on a self-serve install, an unreachable sidecar on the open page is said in the self-serve lines" do
    @agent.workspace.update!(self_serve: true)
    @agent.update!(name: "Iris")
    conversation = create_conversation(@agent)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_timeout

    updates = capture_turbo_stream_broadcasts(conversation) { ConversationSyncJob.perform_now(conversation, refresh: true) }

    assert_equal [ "Iris isn’t answering right now. Here’s everything saved so far." ],
      updates.filter_map { it.at_css(".flash[role=alert] .flash__message")&.text if it["target"] == "flash" }
  end

  test "a message the sidecar refuses says why, and keeps the text to try again" do
    conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 422, body: { error: "computer_unavailable" }.to_json)

    post conversation_submissions_path(conversation), params: { content: "Run ls", request_id: "req-9" }, as: :turbo_stream

    assert_response :unprocessable_entity
    assert_select "turbo-stream[action=update][target=flash] template", /computer is not available here/
    assert_select "turbo-stream[target=composer]", count: 0
  end

  # The approved words: her assistant's name, as she gave it, reaches the page's flash.
  test "a self-serve person whose assistant's computer is refused is told so by its name, with no address where none is set" do
    @agent.workspace.update!(self_serve: true)
    @agent.update!(name: "myBot")
    conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 422, body: { error: "computer_unavailable" }.to_json)

    with_setting(:app, :support_address, Conversation::AnswerBack::NO_SUPPORT_ADDRESS) do
      post conversation_submissions_path(conversation), params: { content: "Run ls", request_id: "req-9" }, as: :turbo_stream
    end

    assert_select "turbo-stream[action=update][target=flash] template", text: "myBot’s computer isn’t available."
  end

  test "the refusal gives the install's support address" do
    @agent.workspace.update!(self_serve: true)
    @agent.update!(name: "myBot")
    conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 422, body: { error: "computer_unavailable" }.to_json)

    with_setting(:app, :support_address, "help@office.example") do
      post conversation_submissions_path(conversation), params: { content: "Run ls", request_id: "req-9" }, as: :turbo_stream
    end

    assert_select "turbo-stream[action=update][target=flash] template",
      text: "myBot’s computer isn’t available. Write to help@office.example for help."
    assert_match "Write to help@office.example and we’ll look into it.", with_setting(:app, :support_address, "help@office.example") { Conversation::Failure.computer_stopped("Jane") }
  end

  # A 1x1 PNG, made here rather than kept as a fixture.
  PNG = Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
  def picture(bytes = PNG, type: "image/png", name: "dot.png") = Rack::Test::UploadedFile.new(StringIO.new(bytes), type, original_filename: name)

  # With no computer to save them on (Conversation::Handover), they say so, as a file does, and nothing is held here.
  test "pictures go to the sidecar as image blocks after the words, typed by their bytes, and are not stored here" do
    conversation = create_conversation(@agent)
    sent = nil
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").with { sent = JSON.parse(it.body) }.to_return(status: 202, body: { id: 1 }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_return(body: { entries: [], cursor: nil, more: false }.to_json)

    post conversation_submissions_path(conversation), params: { content: "What is this?", request_id: "m-3",
      images: [ picture, picture(type: "image/jpeg", name: "dot.jpg") ] }, as: :turbo_stream

    assert_response :success
    image = { "type" => "image", "data" => Base64.strict_encode64(PNG), "mimeType" => "image/png" }
    listed = "What is this?\n\n<attached_files>\n#{Conversation::Attachments::HEADING}\n" \
      "- dot.png (image/png, 70 Bytes): not saved: you have no computer here to save it on.\n" \
      "- dot.jpg (image/png, 70 Bytes): not saved: you have no computer here to save it on.\n</attached_files>"
    assert_equal [ { "type" => "text", "text" => listed }, image, image ], sent["content"].map { it["text"] ? it.merge("text" => words(it["text"])) : it }
    assert_equal 0, ActiveStorage::Blob.count
    assert_select "turbo-stream[action=update][target=composer_error]"
  end

  test "pictures alone are a message" do
    conversation = create_conversation(@agent)
    sent = nil
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").with { sent = JSON.parse(it.body) }.to_return(status: 202, body: { id: 1 }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_return(body: { entries: [], cursor: nil, more: false }.to_json)

    post conversation_submissions_path(conversation), params: { request_id: "m-4", images: [ picture ] }, as: :turbo_stream

    assert_equal [ "text", "image" ], sent["content"].pluck("type")
    assert_equal "\n\n<attached_files>\n#{Conversation::Attachments::HEADING}\n- dot.png (image/png, 70 Bytes): not saved: you have no computer here to save it on.\n</attached_files>",
      words(sent["content"].first["text"]), "the words are the picture's line and the time and date notices alone"
  end

  test "nothing at all is not a message" do
    conversation = create_conversation(@agent)

    post conversation_submissions_path(conversation), params: { content: "", request_id: "m-5" }, as: :turbo_stream

    assert_response :bad_request
  end

  test "too many, too large or not a picture: the composer says why and nothing is sent" do
    conversation = create_conversation(@agent)
    refused = {
      "Attach up to 4 pictures to one message." => Array.new(5) { picture },
      "Each picture must be 5 MB or smaller." => [ picture(PNG + ("\0" * 5.megabytes)) ],
      "Only PNG, JPEG, WebP and GIF pictures can be sent." => [ picture("<svg xmlns='http://www.w3.org/2000/svg'/>", name: "fake.png") ]
    }
    refused.each_with_index do |(reason, images), index|
      post conversation_submissions_path(conversation), params: { content: "Look", request_id: "bad-#{index}", images: images }, as: :turbo_stream

      assert_response :unprocessable_entity
      assert_select "turbo-stream[action=update][target=composer_error] template", reason
    end
  end

  test "a model that cannot look at pictures is refused in the composer, in plain words" do
    conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 422, body: { error: "images_unsupported" }.to_json)

    post conversation_submissions_path(conversation), params: { content: "Look", request_id: "m-6", images: [ picture ] }, as: :turbo_stream

    assert_response :unprocessable_entity
    assert_select "turbo-stream[action=update][target=composer_error] template", /model can't look at pictures/
  end

  test "an agent's name can't be changed from its thread, which has no pencil" do
    conversation = create_conversation(@agent)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(status: 503, body: { error: "unavailable" }.to_json)

    get conversation_path(conversation)
    assert_select "#rename_form", count: 0

    patch conversation_path(conversation), params: { conversation: { title: "Lisbon trip" } }
    assert_response :not_found
    assert_equal "Assistant", @agent.reload.name
  end

  # Branches are no longer made (docs/design.md), but an install may have
  # some: a branch's address still opens it, with nothing to make another.
  test "a branch made before still opens at its address, with no rename, no branch line and no way to branch" do
    conversation = create_conversation(@agent)
    conversation.messages.create!(entry_key: "5", entry_id: 5, role: "assistant", content: "Lisbon.")
    branch = @agent.conversations.create!(request_id: "b-4", durable_id: "43", parent: conversation, root: conversation,
      forked_at_entry_id: 5, title: "Assistant (branch)")
    branch.messages.create!(entry_key: "5", entry_id: 5, role: "assistant", content: "Lisbon.")
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/(12|43)}).to_return(status: 503, body: { error: "unavailable" }.to_json)

    get conversation_path(branch)
    assert_response :ok
    assert_select ".chat__title", "Assistant (branch)"
    assert_select ".ui-bubble", text: "Lisbon."
    assert_select "#rename_form, .chat__branch, .message__branches, #command_branch, #command_tree", count: 0
    assert_select "a[href=?]", "/conversations/#{branch.id}/tree", count: 0
    assert_select "form[action=?]", "/conversations/#{branch.id}/forks", count: 0

    get conversation_path(conversation)
    assert_select ".message__branches", count: 0
    post "/conversations/#{conversation.id}/forks", params: { message_id: conversation.messages.sole.id, request_id: "b-5" }
    assert_response :not_found
    get "/conversations/#{conversation.id}/tree"
    assert_response :not_found
    assert_equal 1, conversation.reload.branches.count
  end

  test "/model and /thinking change the agent and go back to the conversation" do
    conversation = create_conversation(@agent)
    level = (%w[ low high ] - [ @agent.thinking_level ]).first

    patch agent_path(@agent), params: { command: "thinking", agent: { thinking_level: level } }, headers: { "Referer" => conversation_url(conversation) }
    assert_redirected_to conversation_url(conversation)
    assert_equal level, @agent.reload.thinking_level
    assert_equal "Saved. Assistant uses this from the next message.", flash[:notice]

    patch agent_path(@agent), params: { command: "model", agent: { model: "someone/else" } }, headers: { "Referer" => conversation_url(conversation) }
    assert_redirected_to conversation_url(conversation)
    assert_match(/No model matches that name/, flash[:alert])

    theirs = create_user(name: "Mallory").agents.sole
    patch agent_path(theirs), params: { command: "thinking", agent: { thinking_level: "off" } }
    assert_response :not_found
  end
end
