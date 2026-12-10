require "test_helper"
require_relative "../../test_helpers/stored_agent_test_helper"

class Conversation::ListingCompatibilityTest < ActiveSupport::TestCase
  include StoredAgentTestHelper

  setup do
    @user = User.create!(oidc_sub: "list-owner", email: "list@example.com")
    @workspace = @user.personal_workspace
  end

  test "preview keeps legacy prose and skips newer tool markers and whitespace" do
    thread = stored_thread("Scout", "scout")
    calls = [ { "id" => "one", "name" => "write" }, { "id" => "two", "name" => "read" } ]
    prose = "[tool: write]The notes are ready.[tool: read]"
    # Legacy messages arrived before list_preview was written on save.
    [ prose, "\t[tool: write] \n\r[tool: read] ", " \t\r\n" ].each_with_index do |content, i|
      id = i + 1
      thread.messages.insert!({ entry_key: id.to_s, entry_id: id, role: "assistant", content: content,
        tool_calls: calls, list_preview: nil })
      # And before sealing: plaintext.
      thread.messages.where(entry_id: id).update_all([ "content = ?", content ])
    end

    assert_equal prose, @workspace.conversations.with_preview.find(thread.id).preview
  end

  test "title sorting folds ASCII and breaks ties by newest id" do
    first = stored_thread("Harbor", "harbor-one")
    before = stored_thread("alpine", "alpine")
    tie = stored_thread("hARBOR", "harbor-two")
    after = stored_thread("Zebra", "zebra")
    assert_equal [ before, tie, first, after ], @workspace.conversations.threads.sorted_by("title").to_a
  end

  test "name search folds ASCII and treats wildcard characters literally" do
    match = stored_thread("Harbor 100%_\\ Plan", "harbor")
    stored_thread("Harbor 100XX\\ Plan", "decoy")
    assert_equal [ match ], @workspace.conversations.threads.search(" hARBOR 100%_\\ ").to_a,
      "find the literal agent name regardless of ASCII case"
  end

  test "saving a reply broadcasts its preview to the workspace" do
    thread = stored_thread("Scout", "scout")
    updates = capture_turbo_stream_broadcasts([ @workspace, :conversations ]) do
      thread.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "The route is ready.")
    end

    assert_equal "The route is ready.", thread.messages.last.content
    target = ActionView::RecordIdentifier.dom_id(thread, :row)
    row = updates.reverse.find { it["target"] == target }
    assert row, "saving the reply must update its list row"
    assert_equal [ "replace", "morph" ], %w[ action method ].map { |key| row[key] }
    assert_equal "The route is ready.", row.at("template .conversation-row__preview").text
  end

  private
    def stored_thread(name, email_name)
      stored_agent(@user, name: name, email_name: email_name).conversations.create!(request_id: "thread")
    end
end
