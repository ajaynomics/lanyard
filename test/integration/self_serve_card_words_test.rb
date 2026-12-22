require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A walk-through: a self-serve owner's cards said "Allow send email?",
# "Ran forget note", our names for her assistant's tools. Hers are in the approved
# words: "Send this email?", "Go ahead in Google Calendar?", "Done", "You said
# no", "Didn’t go through". Every tool there is, a new one too, is walked: its
# card, its answered states and its notice never show a tool's name.
class SelfServeCardWordsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper
  include VoipmsTestHelper
  include ActionCable::TestHelper

  SNAKE = /\b[a-z0-9]+(?:_[a-z0-9]+)+\b/
  # Tool::AddRoutine's refusal as the clock passed her reminder's time, and one about anything else.
  PASSED = "2027-03-10T14:09 has already passed: it is now 2027-03-10 14:09 in your time zone. Give a time in the future.".freeze
  NO_LIST = "You have no task list of your own to keep it on.".freeze

  setup do
    install_sidecar_settings
    install_email_settings
    install_voipms_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.update!(name: "Jane")
    @agent.update_column(:phone_number, "6475550123") # her number from the pool, so she texts
    @agent.workspace.update!(self_serve: true)
    @conversation = create_conversation(@agent)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/12/wakes}).to_return(body: { rung: true }.to_json)
  end

  teardown do
    remove_sidecar_settings
    remove_email_settings
    remove_voipms_settings
  end

  test "her cards' titles in the approved words, and an ordinary owner's as they were" do
    { "send_email" => "Send this email?", "send_text" => "Send this text?", "forget_note" => "Forget this note?",
      "remove_routine" => "Stop this reminder?", "mcp__calendar__create_event" => "Go ahead in Google Calendar?",
      "mcp__imap__search_messages" => "Go ahead in your email?", "mcp__calendar__respond_to_event" => "Answer this invite?",
      "mcp__wiki__edit_page" => "Go ahead?" }.each do |tool, title|
      card = waiting(tool)
      assert_equal title, Invocation::Card.new(card).title, tool
      assert_equal title, card.card_title, "#{tool}'s notice"
      next unless card.asks == :approval # a connector's, with none connected here, is titled but not answered
      get approval_path(card)
      assert_select ".approval .ui-card__title", { text: title }, tool
    end

    @agent.workspace.update!(self_serve: false)
    assert_equal "Allow send email?", Invocation::Card.new(@conversation.reload.invocations.find_by!(tool_name: "send_email")).title
  end

  test "her card's sheet opens the conversation in those words; an ordinary owner's opens Jane's thread" do
    card = waiting("forget_note")
    get approval_path(card)
    assert_select "a[href=?]", conversation_path(@conversation), text: "Open Jane’s conversation"
    assert_select "a", text: /thread/, count: 0

    @agent.workspace.update!(self_serve: false)
    get approval_path(card)
    assert_select "a[href=?]", conversation_path(@conversation), text: "Open Jane's thread"
  end

  test "an answered card says Done, You said no or Didn’t go through, and one running Doing it now…" do
    { "succeeded" => "Done", "denied" => "You said no", "failed" => "Didn’t go through", "running" => "Doing it now…" }.each do |state, words|
      card = @conversation.invocations.create!(task_id: "7", call_id: "toolu_#{state}", tool_name: "forget_note",
        arguments: { "key" => "k" }, digest: state, state: state, expires_at: 1.hour.from_now)
      get approval_path(card)
      assert_select ".ui-trace__title", { text: words }, state
    end
  end

  # A live walk found her card showing a raw id, an ISO time and "What it does".
  test "her waiting card shows no id and no ISO time, says the time in words in her zone, and has no What it does" do
    @agent.update!(time_zone: "Eastern Time (US & Canada)")
    card = @conversation.invocations.create!(task_id: "7", call_id: "toolu_forget_at", tool_name: "send_text",
      arguments: { "key" => "dentist", "note_id" => "n_8f3c2a91", "id" => "evt-4b1d77", "at" => "2026-12-09T20:00:00Z" },
      digest: "forget-at", state: "awaiting_person", expires_at: 1.hour.from_now)
    at = ActiveSupport::TimeZone["America/Toronto"].iso8601("2026-12-09T20:00:00Z")
    words = "#{Routine.in_words(at, twelve_hour: true)} #{PhoneNumberOrder::Place.zone_words("America/Toronto")}"

    get approval_path(card)

    fields = css_select(".approval .ui-fields").text
    assert_includes fields, "dentist"
    assert_includes fields, words
    assert_not_includes fields, "n_8f3c2a91"
    assert_not_includes fields, "evt-4b1d77"
    assert_no_match(/\d{4}-\d{2}-\d{2}T/, css_select(".approval").text)
    assert_select ".approval", text: /What it does/, count: 0

    @agent.workspace.update!(self_serve: false)
    get approval_path(card)
    assert_includes css_select(".approval .ui-fields").text, "evt-4b1d77"
    assert_select ".approval summary", text: "What it does"
  end

  test "her waiting card writes a number as her screens do, (647) 555-0123, and an ordinary owner's as given" do
    card = @conversation.invocations.create!(task_id: "7", call_id: "toolu_text_number", tool_name: "send_text",
      arguments: { "key" => "walk", "to" => "6475550123", "cc" => [ "16475550199" ] },
      digest: "text-number", state: "awaiting_person", expires_at: 1.hour.from_now)

    get approval_path(card)
    fields = css_select(".approval .ui-fields").text
    assert_includes fields, "(647) 555-0123"
    assert_includes fields, "(647) 555-0199"
    assert_not_includes fields, "6475550123"

    @agent.workspace.update!(self_serve: false)
    get approval_path(card)
    assert_includes css_select(".approval .ui-fields").text, "6475550123"
  end

  test "no card of any tool, waiting or answered, nor its notice, names a tool to her" do
    Rails.application.eager_load!
    names = (Tool.descendants + Tool::Catalog.built_ins).filter_map { it.tool_name if it.respond_to?(:tool_name) }.uniq
    names += %w[ mcp__calendar__create_event mcp__gmail__send_message mcp__wiki__edit_page use_tool ]
    assert_operator names.size, :>, 40, "every tool is walked"

    found = names.flat_map do |tool|
      %w[ awaiting_person succeeded denied failed ].flat_map do |state|
        answered = state != "awaiting_person"
        card = @conversation.invocations.create!(task_id: "7", call_id: "toolu_#{tool}_#{state}".first(60), tool_name: tool,
          arguments: answered ? { "note_key" => "raw_input" } : {}, digest: "#{tool}-#{state}", state: state, expires_at: 1.hour.from_now,
          result: ({ "raw_result" => true } if state == "succeeded"), error: ("raw_error" if state == "failed"))
        get approval_path(card)
        words = css_select(".ui-card__title, .ui-trace__title").map(&:text)
        # Answered, a card is its title and state alone: never its raw input, result or error.
        words += css_select(".ui-trace .ui-code").map { "raw detail: #{it.text.squish}" } if answered
        words += [ card.card_title, Invocation::Card.new(card).title ] if state == "awaiting_person"
        words.compact.filter_map { |text| "#{tool} #{state}: #{text}" if names_a_tool?(text, tool) }
      end
    end
    assert_empty found, "A tool's name on a self-serve owner's card:\n#{found.join("\n")}"
  end

  # Her reminder for 2:09 failed as the clock passed it, Jane set it again for 2:10 in the
  # same turn and it went, and the thread showed a red "Didn’t go through" above "Done". She sees how it ended.
  test "a call that failed, then went through when made again in the same turn, isn't shown to her; the one that went says Done" do
    failed = call("toolu_a", "failed", error: PASSED)
    went = call("toolu_b", "succeeded", arguments: { "at" => "2027-03-10T14:10", "prompt" => "Stretch" })

    assert_equal "Done", trace_title(went)
    assert_nil trace_title(failed)
    assert_equal [ failed.dom_target ], fetched.css(".tool-call[hidden]").map { it["id"] }, "its place stays, hidden, for the page's next redraw"
  end

  test "a failure stays shown when nothing after it in its turn went through as the same call" do
    failed = call("toolu_a", "failed")
    call("toolu_b", "failed")
    call("toolu_c", "succeeded", tool: "forget_note")
    call("toolu_d", "succeeded", task: "8")
    assert_equal "Didn’t go through", trace_title(failed)

    call("toolu_0", "succeeded", task: "9")
    later_failed = call("toolu_1", "failed", task: "9")
    assert_equal "Didn’t go through", trace_title(later_failed), "a try that went before it isn't a retry"

    use = call("toolu_u1", "failed", tool: "use_tool", arguments: { "name" => "mcp__calendar__create_event", "arguments" => {} }, task: "10")
    call("toolu_u2", "succeeded", tool: "use_tool", arguments: { "name" => "mcp__calendar__list_events", "arguments" => {} }, task: "10")
    assert_equal "Didn’t go through", trace_title(use), "another connector's call isn't the same call"
  end

  # A failure to one person is never hidden by a send to another that went.
  test "a failure stays shown when what went after it in its turn was for someone or something else" do
    bob = call("toolu_e1", "failed", tool: "send_email", arguments: { "to" => [ "bob@example.test" ], "subject" => "Hi", "body" => "Hello" })
    call("toolu_e2", "succeeded", tool: "send_email", arguments: { "to" => [ "carol@example.test" ], "subject" => "Hi", "body" => "Hello" })
    assert_equal "Didn’t go through", trace_title(bob)

    text = call("toolu_t1", "failed", tool: "send_text", arguments: { "to" => "5555550123", "body" => "On my way" }, task: "11")
    call("toolu_t2", "succeeded", tool: "send_text", arguments: { "to" => "5555550177", "body" => "On my way" }, task: "11")
    assert_equal "Didn’t go through", trace_title(text)

    dentist = call("toolu_r1", "failed", arguments: { "at" => "2027-03-10T14:09", "prompt" => "Call the dentist" }, task: "12")
    call("toolu_r2", "succeeded", arguments: { "at" => "2027-03-10T14:10", "prompt" => "Stretch" }, task: "12")
    assert_equal "Didn’t go through", trace_title(dentist), "another reminder isn't the same one set again"
  end

  # The same words at another time are the same reminder set again only after a refusal of
  # its time (Tool::AddRoutine.retimed?); "Take meds" at 8am that failed for any other reason is not the 8pm one.
  test "a failure stays shown when the same words went at another time after a failure that wasn't about its time" do
    morning = call("toolu_m1", "failed", arguments: { "at" => "2027-03-10T08:00", "prompt" => "Take meds" }, error: NO_LIST, task: "13")
    call("toolu_m2", "succeeded", arguments: { "at" => "2027-03-10T20:00", "prompt" => "Take meds" }, task: "13")
    assert_equal "Didn’t go through", trace_title(morning)

    schedule = call("toolu_s1", "failed", arguments: { "schedule" => "every day at 8am", "prompt" => "Take meds" }, error: NO_LIST, task: "14")
    call("toolu_s2", "succeeded", arguments: { "schedule" => "every day at 8pm", "prompt" => "Take meds" }, task: "14")
    assert_equal "Didn’t go through", trace_title(schedule)
  end

  test "an ordinary owner still sees every try, and her card's own sheet still says it didn't go through" do
    failed = call("toolu_a", "failed")
    call("toolu_b", "succeeded")

    get approval_path(failed)
    assert_select ".ui-trace__title", "Didn’t go through"

    @agent.workspace.update!(self_serve: false)
    assert_equal "Failed to run add routine", trace_title(failed)
  end

  test "when the try again goes through, the failed one is redrawn on her open page, so it goes without a reload" do
    failed = call("toolu_a", "failed", error: PASSED)
    other = call("toolu_x", "failed", tool: "forget_note")
    another = call("toolu_y", "failed", arguments: { "at" => "2027-03-10T14:09", "prompt" => "Call the dentist" }, error: PASSED)
    elsewhen = call("toolu_z", "failed", arguments: { "at" => "2027-03-10T08:00", "prompt" => "Stretch" }, error: NO_LIST)
    try_again = call("toolu_b", "running")

    redrawn = capture_turbo_stream_broadcasts(@conversation) { try_again.update!(state: "succeeded", result: {}) }.select { it["action"] == "refetch" }
    assert_includes redrawn.map { it["target"] }, failed.dom_target
    assert_not_includes redrawn.map { it["target"] }, other.dom_target
    assert_not_includes redrawn.map { it["target"] }, another.dom_target
    assert_not_includes redrawn.map { it["target"] }, elsewhen.dom_target, "another time's, failed for another reason"

    @agent.workspace.update!(self_serve: false)
    again = call("toolu_c", "running")
    redrawn = capture_turbo_stream_broadcasts(@conversation) { again.update!(state: "succeeded", result: {}) }.select { it["action"] == "refetch" }
    assert_not_includes redrawn.map { it["target"] }, failed.dom_target, "an ordinary owner's page keeps every try"
  end

  private
    def call(call_id, state, tool: "add_routine", arguments: { "at" => "2027-03-10T14:09", "prompt" => "Stretch" }, task: "7", error: nil)
      @conversation.invocations.create!(task_id: task, call_id:, tool_name: tool, arguments:, digest: call_id, state:, error:)
    end

    # Its step's title, as her open page fetches it (Invocation#show); nil where none is shown.
    def trace_title(invocation)
      get conversation_invocation_path(@conversation, invocation), headers: { "Accept" => "text/vnd.turbo-stream.html" }
      assert_response :ok
      fetched.css(".tool-call:not([hidden]) .ui-trace__title").first&.text&.squish
    end

    # What the last fetch drew in the call's place: its turbo-stream's template.
    def fetched
      template = response.body[%r{<template>(.*)</template>}m, 1]
      assert template, response.body
      Nokogiri::HTML5.fragment(template)
    end

    def waiting(tool)
      @conversation.invocations.create!(task_id: "7", call_id: "toolu_#{tool}".first(60), tool_name: tool, arguments: {},
        digest: tool, state: "awaiting_person", expires_at: 1.hour.from_now)
    end

    def names_a_tool?(text, tool)
      text.start_with?("raw detail:") || [ tool, tool.humanize(capitalize: false), tool.tr("_", " ") ].any? { text.downcase.include?(it.downcase) } ||
        text.match?(SNAKE)
    end
end
