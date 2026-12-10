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

  # As self_serve_banned_words_test.rb has them.
  BANNED = [
    /\b(?:agents?|tools?|install(?:s|ed|ing|ation)?|threads?|tokens?|connectors?|claude|chatgpt|gpt|opus|sonnet|haiku|gemini|codex)\b/i,
    /\bAI\b/
  ].freeze
  SNAKE = /\b[a-z0-9]+(?:_[a-z0-9]+)+\b/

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

  private
    def waiting(tool)
      @conversation.invocations.create!(task_id: "7", call_id: "toolu_#{tool}".first(60), tool_name: tool, arguments: {},
        digest: tool, state: "awaiting_person", expires_at: 1.hour.from_now)
    end

    def names_a_tool?(text, tool)
      text.start_with?("raw detail:") || [ tool, tool.humanize(capitalize: false), tool.tr("_", " ") ].any? { text.downcase.include?(it.downcase) } ||
        text.match?(SNAKE) || BANNED.any? { text.match?(it) }
    end
end
