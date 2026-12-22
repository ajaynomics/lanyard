require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Summarizing earlier messages: the summary in
# place, the context meter, and what frames say while one is made.
class ConversationCompactionTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActionCable::TestHelper

  setup do
    install_sidecar_settings
    @agent = create_user.agents.sole
    @conversation = create_conversation(@agent)
    @scope = { actorId: @agent.user_id.to_s, workspaceId: @agent.id.to_s }
  end
  teardown { remove_sidecar_settings }

  # A person's message and the reply that finished it.
  def finished_turn(asked_at, replied_at)
    [ @conversation.messages.create!(entry_key: asked_at.to_s, entry_id: asked_at, role: "user", content: "Plan Lisbon"),
      @conversation.messages.create!(entry_key: replied_at.to_s, entry_id: replied_at, role: "assistant", content: "Here's Lisbon.") ]
  end

  test "a summary shows closed, titled, with its own words and not the frame the model reads it in" do
    summary = @conversation.messages.create!(entry_key: "9", entry_id: 9, role: "summary",
      content: "The conversation history before this point was compacted into the following summary:\n\n<summary>\nThey planned **Lisbon**.\n</summary>")

    html = Nokogiri::HTML.fragment(ApplicationController.render(partial: "messages/message", locals: { message: summary }))

    details = html.at_css("details#message_#{summary.id}")
    assert details
    assert_nil details["open"]
    assert_equal "9", details["data-entry-id"]
    assert_equal "Earlier messages summarized", details.at_css("summary").text.strip
    assert_equal "Lisbon", details.at_css("strong").text
    assert_not_includes html.text, "compacted into the following summary"
  end

  # Copied from core/compaction-stall-tests.
  # A summary made beside the reply (background) or asked for after it lands
  # after the reply in entry order; the page must not then end on the marker,
  # which reads as a turn that stopped.
  test "a summary finished after the reply doesn't leave the page ending on it" do
    @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Plan Lisbon")
    @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "assistant", content: "Booked.")
    @conversation.messages.create!(entry_key: "3", entry_id: 3, role: "summary", content: "<summary>\nLisbon\n</summary>")

    shown = Conversation::Page.new(@conversation).messages
    assert_includes shown.map(&:role), "summary", "the summary stays on the page"
    assert_equal "assistant", shown.last.role, "the reply, not the marker, ends the page"
  end


  # The sidecar records a summary once the reply it was made during is done, so by entry it comes after that reply
  # (383 of 387 in production). Drawn there, the page ends on "Earlier messages summarized" and looks stuck.
  test "a summary recorded after a finished reply shows above that last turn, so the page ends on the reply" do
    asked, reply = finished_turn(1, 2)
    summary = @conversation.messages.create!(entry_key: "3", entry_id: 3, role: "summary", content: "<summary>\nx\n</summary>")

    page = Conversation::Page.new(@conversation)
    assert_equal [ summary, asked, reply ], page.messages
    assert_nil page.earlier, "nothing before the thread's first turn, though the summary is drawn first"
  end

  test "a summary drawn above its turn doesn't move where the next page up ends" do
    (1..Conversation::Page::SIZE + 2).each do |n|
      @conversation.messages.create!(entry_key: n.to_s, entry_id: n, role: n.odd? ? "user" : "assistant", content: "Message #{n}")
    end
    @conversation.messages.create!(entry_key: "summary", entry_id: Conversation::Page::SIZE + 3, role: "summary", content: "<summary>\nx\n</summary>")
    page = Conversation::Page.new(@conversation)

    assert_equal "summary", page.messages[-3].role
    assert_equal page.messages.map(&:entry_id).min, page.earlier, "the next page up ends before the page's lowest entry"
    assert_empty Conversation::Page.new(@conversation, before: page.earlier).messages & page.messages, "no turn on both pages"
  end

  test "a summary after a turn that isn't finished stays where it was recorded" do
    asked = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Plan Lisbon")
    working = @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "assistant", content: "",
      tool_calls: [ { "id" => "call-1", "name" => "web_search", "arguments" => {} } ])
    summary = @conversation.messages.create!(entry_key: "3", entry_id: 3, role: "summary", content: "<summary>\nx\n</summary>")

    assert_equal [ asked, working, summary ], Conversation::Page.new(@conversation).messages
  end

  test "a summary recorded after a finished reply goes in live above that turn, not at the bottom" do
    asked, _reply = finished_turn(1, 2)
    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.messages.create!(entry_key: "3", entry_id: 3, role: "summary", content: "<summary>\nx\n</summary>")
    end

    summary = streams.find { it.to_html.include?("message-summary") }
    assert summary, "the summary is broadcast"
    assert_equal [ "before", ActionView::RecordIdentifier.dom_id(asked) ], [ summary["action"], summary["target"] ]
  end

  test "the context meter measures the newest reply against the model's size and where it summarizes, and waits after a summary" do
    stub_models(compact_at: 262_144)
    @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Hi", usage: { "totalTokens" => 51_000 })
    @conversation.messages.create!(entry_key: "2", entry_id: 2, role: "assistant", content: "More", usage: { "totalTokens" => 84_321 })
    @conversation.messages.create!(entry_key: "3", entry_id: 3, role: "assistant", content: "", usage: { "totalTokens" => 0 })

    assert_includes usage_html, "8% · 84k of 1M tokens"
    assert_includes usage_html, "Automatic, at 262k"

    @conversation.messages.create!(entry_key: "4", entry_id: 4, role: "summary", content: "<summary>\nx\n</summary>")
    assert_includes usage_html, "Summarized; measured after the next reply"

    @conversation.messages.create!(entry_key: "5", entry_id: 5, role: "assistant", content: "After", usage: { "totalTokens" => 12_400 })
    assert_includes usage_html, "1% · 12k of 1M tokens"
    assert_includes usage_html, "last done less than a minute ago"
  end

  test "no meter before a reply, or when the sidecar can't say how large the model is" do
    Rails.cache.with_local_cache do
      stub_models(compact_at: 262_144)
      assert_includes usage_html, "Measured after the first reply"
      assert_not_includes usage_html, "status-line__room"

      ModelCatalog.forget
      stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
      @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Hi", usage: { "totalTokens" => 900 })
      assert_includes usage_html, "900 tokens"
      assert_not_includes usage_html, "status-line__room"
      assert_not_includes usage_html, "Summarizing"
    end
  end

  test "a frame says a summary is being made, then that it failed; a page load asks the sidecar" do
    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.receive_frame(seq: 1, busy: true, tail: "", failure: nil, compaction: { "trigger" => "threshold" })
    end
    assert_includes live(streams), "Summarizing earlier messages…"
    assert_not_includes live(streams), "Working…"

    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.receive_frame(seq: 2, busy: false, tail: "", failure: nil, compaction: nil, compaction_failed: { "trigger" => "manual" })
    end
    assert_includes live(streams), "Couldn't summarize earlier messages. Type /compact to try again."
    assert_equal "idle", @conversation.reload.status

    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: @scope)
      .to_return(body: { status: "idle", compaction: { trigger: "manual" }, compactionFailed: nil }.to_json)
    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.refresh_status! }
    assert_includes live(streams), "Summarizing earlier messages…"
    assert @conversation.compacting?
    assert_not @conversation.compaction_failed?
  end

  test "the notes file's size shows under the meter, from the last frame or a page load, and says when it was too large" do
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.receive_frame(seq: 1, busy: false, tail: "", failure: nil, notes_file: { "bytes" => 3_000 }, usage: { "totalTokens" => 5 })
    end
    assert_equal 3_000, @conversation.reload.notes_file_bytes
    assert_includes streams.find { it["target"] == "status_details_conversation_#{@conversation.id}" }.to_html, "AGENTS.md, 3 KB"

    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: @scope).to_return(body: { status: "idle", notesFile: { bytes: 40_000 } }.to_json)
    @conversation.refresh_status!
    assert_includes usage_html, "AGENTS.md, 40 KB, too large to read (up to 32 KB)"

    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: @scope).to_return(body: { status: "idle", notesFile: nil }.to_json)
    @conversation.refresh_status!
    assert_nil @conversation.reload.notes_file_bytes
    assert_not_includes usage_html, "Notes file"
  end

  test "a run that waited for a summary that failed says so in words" do
    assert_equal "couldn’t summarize earlier messages. Type /compact to try again.",
      ApplicationController.helpers.failure_text("compaction_failed")
    assert_equal "the model’s provider refused to summarize earlier messages (safety filter). Switching model may help, or type /compact to try again.",
      ApplicationController.helpers.failure_text("compaction_refused")
  end

  test "a summary the provider refused says why, from a frame and from a page load" do
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    streams = capture_turbo_stream_broadcasts(@conversation) do
      @conversation.receive_frame(seq: 2, busy: false, tail: "", failure: nil, compaction: nil,
        compaction_failed: { "trigger" => "threshold", "reason" => "refused" })
    end
    assert_includes live(streams), "Couldn’t summarize earlier messages: the model’s provider refused (safety filter). Switching model may help, or type /compact to try again."

    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: @scope)
      .to_return(body: { status: "idle", compaction: nil, compactionFailed: { trigger: "threshold", reason: "refused" } }.to_json)
    streams = capture_turbo_stream_broadcasts(@conversation) { @conversation.refresh_status! }
    assert_includes live(streams), "the model’s provider refused (safety filter)"
    assert @conversation.compaction_failed?
    assert_equal "refused", @conversation.compaction_failure_reason
  end

  test "compact sends the request id and the words, and leaves out words that were not given" do
    with_words = stub_request(:post, "#{SIDECAR}/v1/conversations/12/compactions")
      .with(body: @scope.merge(requestId: "c-1", instructions: "Keep the dates")).to_return(status: 202, body: { id: "31" }.to_json)
    without = stub_request(:post, "#{SIDECAR}/v1/conversations/12/compactions")
      .with(body: @scope.merge(requestId: "c-2")).to_return(status: 202, body: { id: "32" }.to_json)

    @conversation.compact(request_id: "c-1", instructions: "Keep the dates")
    @conversation.compact(request_id: "c-2")

    assert_requested with_words
    assert_requested without
  end

  private
    def stub_models(compact_at:)
      stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [
        { id: @agent.model, name: "Model", thinkingLevels: %w[ medium ], images: true, contextWindow: 1_000_000, compactAt: compact_at }
      ] }.to_json)
    end

    def usage_html = ApplicationController.render(partial: "conversations/status_line", locals: { conversation: @conversation })

    def live(streams) = streams.find { it["target"] == "live_conversation_#{@conversation.id}" }.to_html
end
