require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/bluebubbles_test_helper"

# iMessage from the person's own phone (docs/imessage.md): the four tools,
# picked one by one, the person approving every send, and a send that never
# goes twice.
class Tool::ImessageTest < ActiveSupport::TestCase
  include AgentTestHelper
  include BluebubblesTestHelper
  include ActiveJob::TestHelper

  setup do
    install_bluebubbles_settings
    @maya = create_user(name: "Maya")
    @agent = @maya.agents.sole
    @conversation = create_conversation(@agent)
    @agent.update!(tool_names: @agent.tool_names | %w[ imessage_chats imessage_history imessage_attachment imessage_send ])
  end

  teardown { remove_bluebubbles_settings }

  test "an agent has each only where the install has BlueBubbles and the person picked it" do
    assert_equal %w[ imessage_chats imessage_history imessage_send ], imessage_names(:tools)
    assert_equal %w[ imessage_attachment ], imessage_names(:lookup)
    @agent.switch_tool("imessage_send", false)
    assert_equal %w[ imessage_chats imessage_history ], imessage_names(:tools)
    assert_equal %w[ imessage_attachment ], imessage_names(:lookup)
    @agent.switch_tool("imessage_attachment", false)
    assert_empty imessage_names(:lookup)
    @agent.switch_tool("imessage_attachment", true)

    with_setting(:bluebubbles, :password, nil) do
      assert_empty imessage_names(:tools)
      assert_empty imessage_names(:lookup)
      assert_equal "failed", run_call("imessage_chats", "c1", {})[:status] == "done" && @conversation.invocations.find_by!(call_id: "c1").state
    end
  end

  test "it finds chats, and reads one as the person's and others' words, oldest first" do
    stub_bluebubbles(messages: [ bluebubbles_message("See you at 7", from_me: true, guid: "m2"), bluebubbles_message("Dinner?", guid: "m1") ])
    chats = run_call("imessage_chats", "c1", { "query" => "robin" })[:result]
    assert_equal [ FAMILY ], chats[:chats].pluck(:guid)

    history = run_call("imessage_history", "c2", { "chat" => MAYA })[:result]
    assert_equal [ [ "Maya Patel <+14165550199>", "Dinner?" ], [ "Maya", "See you at 7" ] ], history[:messages].map { it.values_at(:from, :text) }
    assert_equal true, history[:messages].last[:delivered]
  end

  test "chat pages are newest first, with stable ties and filtering before the offset" do
    guids = 55.times.map { |i| format("iMessage;+;test-chat-%02d", i) }
    rows = guids.each_with_index.map do |guid, index|
      { guid: guid, displayName: index.even? ? "Matching #{index}" : "Other #{index}",
        lastMessage: { dateCreated: 1_762_700_000_100 - (index == 50 ? 49 : index) } }
    end
    sends = stub_bluebubbles(chats: rows.reverse)

    last = run_call("imessage_chats", "last", { "offset" => 50 })
    assert_not last[:isError], last.dig(:result, :error)
    assert_equal [ guids.last(5), 0 ], [ last[:result][:chats].pluck(:guid), last[:result][:more] ]

    first = run_call("imessage_chats", "first", { "limit" => 50 })[:result]
    assert_equal [ guids.first(50), 5 ], [ first[:chats].pluck(:guid), first[:more] ]
    assert_empty first[:chats].pluck(:guid) & last[:result][:chats].pluck(:guid)

    default = run_call("imessage_chats", "default", {})[:result]
    assert_equal [ guids.first(20), 35 ], [ default[:chats].pluck(:guid), default[:more] ]

    filtered = run_call("imessage_chats", "filtered", { "query" => "mAtChInG", "offset" => 20, "limit" => 5 })[:result]
    assert_equal [ guids.values_at(40, 42, 44, 46, 48), 3 ], [ filtered[:chats].pluck(:guid), filtered[:more] ]

    past = run_call("imessage_chats", "past", { "offset" => 2**64 })[:result]
    assert_equal({ chats: [], more: 0 }, past)
    assert_not_empty Tool::ImessageChats.errors_for("offset" => -1)
    assert_not_empty Tool::ImessageChats.errors_for("limit" => 51)
    assert_empty sends
  end

  test "a photo is listed by its GUID, and saving it names the file in the ledger and fetches its bytes only when the sidecar asks" do
    stub_bluebubbles(messages: [ bluebubbles_message("Look", guid: "m1").merge(attachments: [ { guid: PHOTO, transferName: "IMG_0001.HEIC", mimeType: "image/heic" } ]) ])
    bytes = stub_bluebubbles_attachment("heic-bytes".b)
    history = run_call("imessage_history", "c1", { "chat" => MAYA })[:result]
    assert_equal [ { guid: PHOTO, name: "IMG_0001.HEIC", type: "image/heic" } ], history[:messages].sole[:attachments]

    outcome = run_call("imessage_attachment", "c2", { "attachment" => PHOTO })
    assert_equal true, outcome[:file]
    assert_equal({ attachment: PHOTO, file: { name: "IMG_0001.jpg", type: "image/jpeg", size: 10 } }, outcome[:result])
    assert_not_requested bytes
    invocation = @conversation.invocations.find_by!(call_id: "c2")
    assert_equal "heic-bytes", invocation.download_file.read
    travel(Invocation::FILE_WITHIN + 1.minute) { assert_nil invocation.reload.download_file }
    assert_equal "done", run_call("imessage_history", "c1", { "chat" => MAYA })[:status]
    assert_nil @conversation.invocations.find_by!(call_id: "c1").download_file, "only a tool that saves a file can be fetched"
  end

  test "an attachment over 25 MB is saved like any other, and one not a GUID is refused" do
    stub_bluebubbles_attachment("", size: 30.megabytes)
    outcome = run_call("imessage_attachment", "c1", { "attachment" => PHOTO })
    assert_equal true, outcome[:file]
    assert_equal 30.megabytes, outcome[:result][:file][:size]

    assert_not_empty Tool::ImessageAttachment.errors_for("attachment" => "/Users/someone/Library/Messages/Attachments/a.heic")
    assert_not_empty Tool::ImessageAttachment.errors_for("attachment" => "#{PHOTO}/../../server")
    assert_empty Tool::ImessageAttachment.errors_for("attachment" => "at_0_#{PHOTO}")
  end

  test "each send waits for the person, even where the install allows everything, and offers no Always" do
    sends = stub_bluebubbles
    with_setting(:app, :approvals, "allow") do
      assert_equal "waiting", receive("imessage_send", { "chat" => MAYA, "bubbles" => [ "Running late", "10 min" ] }, call_id: "c1")[:status]
      assert_equal "done", run_call("imessage_chats", "c0", {})[:status], "reads don't ask"
    end
    invocation = @conversation.invocations.find_by!(call_id: "c1")
    assert_empty invocation.always_choices
    assert_equal "Send 2 iMessages to Maya Patel (Maya Patel <+14165550199>)?", Tool::ImessageSend.approval_title(invocation.arguments)
    assert_empty sends

    invocation.approve!(by: @maya)
    outcome = run_call("imessage_send", "c1", { "chat" => MAYA, "bubbles" => [ "Running late", "10 min" ] })
    assert_equal [ "Running late", "10 min" ], sends.pluck("message")
    assert_equal [ MAYA ], sends.pluck("chatGuid").uniq
    assert_equal({ chat: MAYA, bubbles: [ { text: "Running late", status: "delivered" }, { text: "10 min", status: "delivered" } ] }, outcome[:result])
  end

  test "where the install approves everything, a send goes at once, and its record still says what went" do
    sends = stub_bluebubbles
    outcome = with_setting(:app, :approvals, "everything") { run_call("imessage_send", "c1", { "chat" => MAYA, "bubbles" => [ "On my way" ] }) }
    assert_equal [ "On my way" ], sends.pluck("message")
    invocation = @conversation.invocations.find_by!(call_id: "c1")
    assert invocation.succeeded?
    assert_nil invocation.approval
    assert_equal [ "On my way" ], invocation.arguments["bubbles"]
    assert_equal "delivered", outcome[:result][:bubbles].sole[:status]
  end

  test "the card shows each bubble whole and apart, and names a group by its people" do
    stub_bluebubbles
    run_call("imessage_chats", "c0", {})
    receive("imessage_send", { "chat" => FAMILY, "bubbles" => [ "Dinner at 7, at ours", "Bring the dog" ] }, call_id: "c1")
    html = Nokogiri::HTML.fragment(ApplicationController.render(partial: "invocations/invocation", locals: { invocation: @conversation.invocations.find_by!(call_id: "c1") }))
    assert_equal "Send 2 iMessages to Family (Maya Patel <+14165550199>, Robin Lee <robin@example.com>)?", html.at_css(".approval h2, .approval .ui-card__title").text.strip
    assert_equal [ "Dinner at 7, at ours", "Bring the dog" ], html.css(".ui-fields__item").map(&:text)
    assert_equal [ "Allow once", "Deny" ], html.css(".ui-card__actions button").map { it.text.strip }
  end

  # The case of #86, on iMessage: BlueBubbles took a text and gave no answer
  # in time; the call failed as "may or may not have gone", and a retry the
  # person allowed again would send the same words twice.
  test "BlueBubbles takes a send and hangs past the wait: the call says sent, and the agent's retry sends nothing" do
    taken = bluebubbles_taking_then_hanging
    outcome = approved_send("c1", [ "On my way" ])
    assert_equal({ chat: MAYA, bubbles: [ { text: "On my way", status: "delivered" } ] }, outcome[:result], "sent, not failed")
    assert_equal [ "sent", "taken-1" ], @conversation.invocations.find_by!(call_id: "c1").dispatch.values_at(:state, :provider_id)

    retry_outcome = approved_send("c2", [ "On my way" ])
    assert retry_outcome[:isError]
    assert_match(/These same iMessages went to #{Regexp.escape(MAYA)} at .*, so they weren't sent again/, retry_outcome[:result][:error])
    assert_equal 1, taken.size, "sent once"

    travel(Dispatch::REPEAT_WITHIN + 1.minute) { approved_send("c3", [ "On my way" ]) }
    assert_equal 2, taken.size, "the same words later are a new message"
  end

  test "one the chat doesn't show yet is unknown with its key, a retry meanwhile sends nothing, and once shown the agent is told it went" do
    install_sidecar_settings
    told = []
    stub_request(:post, %r{/v1/conversations/12/submissions}).to_return do |request|
      told << JSON.parse(request.body)
      { status: 202, body: { id: told.size, status: "queued" }.to_json }
    end
    taken = bluebubbles_taking_then_hanging(listed_after: 3.minutes)

    outcome = approved_send("c1", [ "First", "Second" ])
    dispatch = @conversation.invocations.find_by!(call_id: "c1").dispatch
    assert_equal({ chat: MAYA, bubbles: [ { text: "First", status: "unknown" }, { text: "Second", status: "not sent" } ], key: dispatch.key,
                   note: Tool::ImessageSend::UNCONFIRMED }, outcome[:result])
    assert dispatch.checking?

    retry_outcome = approved_send("c2", [ "First", "Second" ])
    assert_match(/may have gone and are still being checked \(key #{dispatch.key}\), so they weren't sent again/, retry_outcome[:result][:error])

    travel(Dispatch::CHECK_AFTER + 1.second) { perform_enqueued_jobs(only: DispatchCheckJob, at: Time.current) }
    assert dispatch.reload.checking?, "not shown yet: checked again later"
    travel(10.minutes) do
      perform_enqueued_jobs(only: DispatchCheckJob, at: Time.current)
      perform_enqueued_jobs(only: DispatchReportJob)
    end
    assert_equal [ "sent", "taken-1" ], [ dispatch.reload.state, dispatch.provider_id ]
    assert_match(/imessage_send .*First.*went after all: its id is taken-1\. Don't send it again/, told.sole["content"])
    assert_equal [ "First" ], taken.pluck(:text), "sent once, and nothing after the one in doubt"
  ensure
    remove_sidecar_settings
  end

  test "a bubble in doubt after one that went is sent only once the chat shows it, and is never settled as not sent" do
    stub_bluebubbles(messages: -> { [ bluebubbles_message("First", from_me: true, guid: "m1", at: Time.current.to_i * 1000) ] },
      send: ->(body) { body["message"] == "Second" ? { status: 500, body: "{}" } : { guid: "m1", isFromMe: true, error: 0, isDelivered: true } })
    outcome = approved_send("c1", [ "First", "Second", "Third" ])
    assert_equal [ "delivered", "unknown", "not sent" ], outcome[:result][:bubbles].pluck(:status)
    dispatch = @conversation.invocations.find_by!(call_id: "c1").dispatch

    travel(Dispatch::CHECK_AFTER + 1.second) { dispatch.check }
    assert dispatch.reload.checking?, "the first is in the chat, the second not: not sent yet"
    travel(Dispatch::NOT_LISTED_AFTER + 1.minute) { dispatch.check }
    assert dispatch.reload.unknown?, "still not shown an hour on: unknown, for a person to say"
  end

  test "a send Messages refused is reported as not sent, with why" do
    stub_bluebubbles(send: send_error("1:2: execution error: Messages got an error: Can't make any into type constant. (-1700)"))
    outcome = approved_send("c1", [ "First", "Second" ])
    assert_equal "Approved, but it failed: Bubble 1, \"First\": Messages can't send to that chat's address: it was not sent. Not sent after it: 1. " \
      "Read the chat with imessage_history and tell the person; don't send again on your own.", outcome[:result][:error]
  end

  test "a call whose send was recorded never sends again, even if its job runs twice" do
    taken = bluebubbles_taking_then_hanging(listed_after: 1.day)
    first = approved_send("c1", [ "Hi" ])
    assert first[:result][:key]
    invocation = @conversation.invocations.find_by!(call_id: "c1")

    invocation.update_columns(state: "running", result: nil)
    travel(1.day + 1.minute) { invocation.call_outside }
    assert_equal 1, taken.size, "not sent again"
    assert_match(/Sent once already, so not sent again/, invocation.reload.result["note"], "found in the chat")
  end

  test "new DM via chat/new" do
    g, sends, reqs, n = ->(id, c, *b) { approved_send(id, b, chat: c) }, stub_bluebubbles, stub_chat_new, "+155501"
    assert_not g.call("c1", "iMessage;-;#{n}", "Hi", "2nd")[:isError]
    assert_equal [ [ n ], "Hi", "apple-script", "iMessage" ], reqs.sole.values_at("addresses", "message", "method", "service")
    assert_equal [ "iMessage;-;#{n}", "2nd", "apple-script" ], sends.sole.values_at("chatGuid", "message", "method")
    assert_equal [ "sent", "sent-1" ], @conversation.invocations.sole.reload_dispatch.values_at(:state, :provider_id)
    reqs.clear; sends.clear
    assert_not g.call("c2", "iMessage;-;a@example.test", "Hi")[:isError]
    assert_equal [ [ "a@example.test" ], "iMessage", [] ], [ reqs.sole["addresses"], reqs.sole["service"], sends ]
    reqs.clear; assert_not g.call("c3", MAYA, "Still")[:isError]
    assert_equal [ [], [ "Still" ] ], [ reqs, sends.pluck("message") ]
    %w[ iMessage;+;grp RCS;-;+155507 ].each_with_index { |c, i| assert_match(/no chat/, g.call("b#{i}", c, "Hi")[:result][:error]) }
    assert_empty reqs
  end

  test "any falls back to SMS once" do
    g, sends = ->(id, c, *b) { approved_send(id, b, chat: c) }, stub_bluebubbles
    reqs = stub_chat_new(->(b) { send_error("execution error: (-1728)") if b["service"] == "iMessage" })
    ok = g.call("c4", "any;-;+155501", "SMS", "2nd")
    assert_equal [ false, %w[ iMessage SMS ], "SMS;-;+155501", [ "SMS;-;+155501" ] ], [ ok[:isError], reqs.pluck("service"), ok[:result][:chat], sends.pluck("chatGuid") ]
    reqs = stub_chat_new(send_error("execution error: (-1700)"))
    assert g.call("c6", "iMessage;-;+155503", "Exp")[:isError]; assert_equal %w[ iMessage ], reqs.pluck("service")
    reqs = stub_chat_new(->(_) { raise Net::ReadTimeout })
    assert_equal [ "unknown", %w[ iMessage ] ], [ g.call("c7", "any;-;+155504", "TO")[:result][:bubbles].sole[:status], reqs.pluck("service") ]
  end

  test "second failure raises" do
    stub_bluebubbles; r = stub_chat_new(send_error("execution error: (-1700)"))
    out = approved_send("c5", [ "Hi" ], chat: "any;-;+155502")
    assert_equal [ %w[ iMessage SMS ], "not_sent" ], [ r.pluck("service"), @conversation.invocations.sole.reload_dispatch.state ]
    assert_match(/can't send.*not sent/, out[:result][:error])
  end

  test "approval on a new chat" do
    with_setting(:app, :approvals, "allow") { assert_equal "waiting", receive("imessage_send", { "chat" => "any;-;+155506", "bubbles" => [ "Hi" ] }, call_id: "c9")[:status] }
    inv = @conversation.invocations.sole
    assert_empty inv.always_choices; assert_equal "Send an iMessage to +155506?", Tool::ImessageSend.approval_title(inv.arguments)
  end

  test "alarm turn never sends" do
    s, r = stub_bluebubbles, stub_chat_new
    @conversation.submissions.create!(request_id: "a1", input_digest: "d", payload_digest: "d", definition_digest: "d", context: { "owners_reminder" => true })
    with_setting(:app, :approvals, "allow") { assert_equal "waiting", receive("imessage_send", { "chat" => "iMessage;-;a@example.test", "bubbles" => [ "Hi" ] }, call_id: "c10")[:status] }
    assert @conversation.invocations.sole.awaiting_person?; assert_equal [ [], [] ], [ r, s ]
  end

  test "past the chat limit" do
    stub_bluebubbles(chats: 1000.times.map { { guid: "iMessage;-;+1555#{it}" } })
    r, logs, prev = stub_chat_new, StringIO.new, Rails.logger; Rails.logger = ActiveSupport::Logger.new(logs)
    assert_not approved_send("c11", [ "Old" ], chat: "SMS;-;+155599")[:isError]
    assert_equal [ "SMS" ], r.pluck("service"); assert_includes logs.string, "past_chat_limit"; assert_no_match(/\+155599|Old/, logs.string)
  ensure
    Rails.logger = prev if prev
  end

  test "readable Private-API-off error" do
    stub_bluebubbles; r = stub_chat_new(status: 500, body: { error: { message: "Private API is not enabled!" } }.to_json)
    out = approved_send("c8", [ "Hi" ], chat: "any;-;+155505")
    assert_equal [ %w[ iMessage ], "not_sent" ], [ r.pluck("service"), @conversation.invocations.sole.reload_dispatch.state ]
    assert_match(/Private API.*not sent/, out[:result][:error])
  end

  test "imessage_send reports BlueBubbles lookup errors in in_chat and delivered without leaking numbers or message text" do
    secret_text = "Confidential pickup code 918273"
    stub_bluebubbles(send: ->(_) { raise Net::ReadTimeout })
    stub_request(:post, "#{BLUEBUBBLES}/api/v1/message/query").with(query: { password: "synthetic-mac-password" })
      .to_return(status: 500, body: { status: 500, message: "lookup failed +14165550199 #{secret_text}" }.to_json)

    reported = capture_errors { approved_send("c-inchat", [ secret_text ], chat: MAYA) }
    invocation = @conversation.invocations.find_by!(call_id: "c-inchat")
    dispatch = invocation.reload_dispatch
    in_chat_entries = reported.select { it[:error].is_a?(RuntimeError) && it[:error].message.include?("DurableAssistants::Bluebubbles::Error") }
    assert_equal 1, in_chat_entries.size, "expected 1 RuntimeError report with class name, got #{reported.inspect}"
    entry = in_chat_entries.sole
    assert_equal true, entry[:handled]
    assert_equal :warning, entry[:severity]
    assert_equal({ agent_id: @agent.id, invocation_id: invocation.id, dispatch_id: dispatch.id }, entry[:context].except(:rails, :job))
    [ MAYA, "+14165550199", secret_text ].each do |secret|
      assert_not_includes entry[:error].message + "\n" + entry[:context].except(:rails, :job).inspect, secret
    end

    secret_text_two = "Another private phrase 445566"
    stub_bluebubbles(send: { guid: "sent-undelivered", isFromMe: true, error: 0, isDelivered: false })
    stub_request(:post, "#{BLUEBUBBLES}/api/v1/message/query").with(query: { password: "synthetic-mac-password" })
      .to_return(status: 500, body: { status: 500, message: "poll failed +14165550199 #{secret_text_two}" }.to_json)

    delivered_reports = capture_errors do
      outcome = approved_send("c-delivered", [ secret_text_two ], chat: MAYA)
      assert_equal "sent", outcome[:result][:bubbles].sole[:status]
      assert_nil outcome[:result][:bubbles].sole[:guid]
    end
    delivered_invocation = @conversation.invocations.find_by!(call_id: "c-delivered")
    delivered_entries = delivered_reports.select { it[:error].is_a?(RuntimeError) && it[:error].message.include?("DurableAssistants::Bluebubbles::Error") }
    assert_equal 1, delivered_entries.size, "expected 1 RuntimeError report with class name, got #{delivered_reports.inspect}"
    delivered_entry = delivered_entries.sole
    assert_equal true, delivered_entry[:handled]
    assert_equal :warning, delivered_entry[:severity]
    assert_equal({ agent_id: @agent.id, invocation_id: delivered_invocation.id }, delivered_entry[:context].except(:rails, :job))
    [ MAYA, "+14165550199", secret_text_two ].each do |secret|
      assert_not_includes delivered_entry[:error].message + "\n" + delivered_entry[:context].except(:rails, :job).inspect, secret
    end
  end

  private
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
    def imessage_names(group) = @agent.reload.conversation.definition.fetch(group).pluck(:name).grep(/imessage/)

    def receive(tool, arguments, call_id:)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end

    def run_call(tool, call_id, arguments)
      receive(tool, arguments, call_id: call_id)
      perform_enqueued_jobs(only: InvocationCallJob)
      receive(tool, arguments, call_id: call_id)
    end

    def approved_send(call_id, bubbles, chat: MAYA)
      arguments = { "chat" => chat, "bubbles" => bubbles }
      receive("imessage_send", arguments, call_id: call_id)
      @conversation.invocations.find_by!(call_id: call_id).approve!(by: @maya)
      run_call("imessage_send", call_id, arguments)
    end
end
