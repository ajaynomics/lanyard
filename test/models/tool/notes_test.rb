require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# An agent adds to a note by reading it and saving it back whole, so reading
# must never hand back less than the note while looking like all of it.
class Tool::NotesTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @agent = create_user(name: "Alice").agents.sole
    @conversation = create_conversation(@agent)
  end

  test "a long note read by its exact key and saved back keeps every character" do
    body = "Gift ideas — é ✓\n" + (1..5_000).map { (97 + it % 26).chr }.join
    @agent.memory_lines.remember("gift-ideas", body)
    @agent.memory_lines.remember("gifts-given", "Mentions gift-ideas, so it matches too.")

    notes = use("list_notes", { "query" => "gift-ideas" })[:notes]
    assert_equal %w[ gift-ideas gifts-given ], notes.pluck(:key), "the note named comes first, the other matches after it"
    assert_equal body, notes.first[:body]
    assert_nil notes.first[:cut]

    use("remember_note", { "key" => "gift-ideas", "body" => notes.first[:body] + "\nA scarf" }, call_id: "toolu_2")
    assert_equal body + "\nA scarf", @agent.memory_lines.current.find_by!(key: "gift-ideas").body
  end

  test "in a list, a note over 2,000 characters says it was cut and how long it is; one of 2,000 doesn't" do
    @agent.memory_lines.remember("long", "a" * 2_001)
    @agent.memory_lines.remember("full", "b" * 2_000)

    notes = use("list_notes", {})[:notes].index_by { it[:key] }
    assert_equal "a" * 2_000, notes["long"][:body]
    assert_equal 2_001, notes["long"][:length]
    assert_equal "Only the first 2000 of 2001 characters. list_notes with its exact key gives it whole.", notes["long"][:cut]
    assert_equal "b" * 2_000, notes["full"][:body]
    assert_equal %i[ key body updatedAt ], notes["full"].keys
  end

  test "words that only partly match a key list previews, still marked cut" do
    @agent.memory_lines.remember("long-plan", "c" * 3_000)
    note = use("list_notes", { "query" => "long" })[:notes].sole
    assert_equal 2_000, note[:body].length
    assert note[:cut]
  end

  test "words match a key or a body in any language's case" do
    @agent.memory_lines.remember("summer", "Trip in ÉTÉ")
    @agent.memory_lines.remember("winter", "Snow")

    assert_equal %w[ summer ], use("list_notes", { "query" => "été" })[:notes].pluck(:key)
  end

  test "a match older than one batch is found by calling again from where the search stopped" do
    @agent.memory_lines.remember("oldest", "The rare word")
    # Timestamps written as a record writes them: SQLite's own clock keeps fewer digits.
    MemoryLine.insert_all!((1..ContentSearch::BATCH).map { { agent_id: @agent.id, kind: "note", key: "n#{it}", body: "Routine", created_at: Time.current, updated_at: Time.current } })

    first = use("list_notes", { "query" => "rare" })
    assert_empty first[:notes]
    before = first[:more][/before: ([\d-]+)/, 1]
    second = use("list_notes", { "query" => "rare", "before" => before }, call_id: "toolu_2")
    assert_equal %w[ oldest ], second[:notes].pluck(:key)
    assert_nil second[:more]
  end

  test "a search goes on exactly where it stopped, the latest change first, across batches" do
    start = Time.utc(2026, 1, 1)
    # A line keeps when it was written: the oldest id, written last.
    MemoryLine.insert_all!([ { agent_id: @agent.id, kind: "note", key: "trip-0", body: "Packing", created_at: start + 1.day, updated_at: start + 1.day } ])
    # Ids rise while changes are shuffled, so neither order is the other.
    MemoryLine.insert_all!((1..ContentSearch::BATCH + 100).map do |n|
      { agent_id: @agent.id, kind: "note", key: "n#{n}", body: n.odd? ? "Trip #{n}" : "Routine", updated_at: start + (n * 7 % 600).minutes, created_at: start }
    end)
    matches = @agent.memory_lines.current.select { "#{it.key} #{it.body}".downcase.include?("trip") }.sort_by { [ it.updated_at, it.id ] }.reverse.map(&:key)

    listed, before = [], nil
    20.times do |n|
      result = use("list_notes", { "query" => "trip", "before" => before }.compact, call_id: "toolu_#{n}")
      assert_operator result[:notes].size, :<=, Tool::ListNotes::LIMIT
      listed += result[:notes].pluck(:key)
      assert_equal "trip-0", listed.first, "the one changed last comes first, though its id is the oldest" if n.zero?
      break unless (before = result[:more]&.[](/before: ([\d-]+)/, 1))
    end

    assert_operator matches.size, :>, Tool::ListNotes::LIMIT
    assert_equal matches, listed, "every match once, in the order of its last change"
  end

  test "saving and forgetting add lines to the agent's log; its old note rows are neither read nor changed" do
    old = @agent.notes.create!(key: "dentist", body: "Dr. Lee")
    use("remember_note", { "key" => "seats", "body" => "Window" })
    assert_equal %w[ seats ], use("list_notes", {}, call_id: "toolu_2")[:notes].pluck(:key)

    assert_equal "waiting", use_raw("forget_note", { "key" => "seats" }, call_id: "toolu_3")[:status]
    @conversation.invocations.find_by!(call_id: "toolu_3").approve!(by: @agent.workspace.owner)
    assert_equal({ forgotten: "seats" }, use("forget_note", { "key" => "seats" }, call_id: "toolu_3"))

    assert_equal %w[ note forget ], @agent.memory_lines.order(:id).pluck(:kind)
    assert_empty use("list_notes", {}, call_id: "toolu_4")[:notes]
    assert_equal [ [ "dentist", "Dr. Lee" ] ], [ old.reload.values_at(:key, :body) ]
  end

  test "forgetting a note the log doesn't hold is refused, and adds nothing" do
    @agent.memory_lines.remember("seats", "Window")
    @agent.memory_lines.forget("seats")
    assert_equal "Approved, but it failed: There is no note called seats.", use_forget_approved("seats", call_id: "toolu_1")[:error]
    assert_equal 2, @agent.memory_lines.count
  end

  test "notes saved before the log are listed and read whole once the backfill has run, and never named in the instructions" do
    long = "Gift ideas " + "x" * 3_000
    @agent.notes.create!(key: "gift-ideas", body: long)
    @agent.notes.create!(key: "dentist", body: "Dr. Lee")
    assert_empty use("list_notes", {})[:notes]

    backfill

    assert_equal %w[ dentist gift-ideas ], use("list_notes", {}, call_id: "toolu_2")[:notes].pluck(:key).sort
    assert_equal long, use("list_notes", { "query" => "gift-ideas" }, call_id: "toolu_3")[:notes].first[:body]
    assert_no_match(/dentist|gift-ideas/, @agent.reload.conversation.definition[:instructions])
    assert_equal 2, @agent.notes.count, "the notes stay"
  end

  test "the tools say how to read a note whole, and that saving replaces it" do
    assert_match "pass its exact key to get it whole", @conversation.tool("list_notes").description
    assert_match "read it whole first", @conversation.tool("remember_note").description
  end

  private
    def backfill
      require Rails.root.join("db/migrate/20261215090000_backfill_memory_lines_from_notes.rb")
      ActiveRecord::Migration.suppress_messages { BackfillMemoryLinesFromNotes.new.exec_migration(MemoryLine.connection, :up) }
    end

    def use(tool, arguments, call_id: "toolu_1") = use_raw(tool, arguments, call_id:).fetch(:result)

    def use_raw(tool, arguments, call_id: "toolu_1")
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end

    def use_forget_approved(key, call_id:)
      use_raw("forget_note", { "key" => key }, call_id:)
      @conversation.invocations.find_by!(call_id:).approve!(by: @agent.workspace.owner)
      use("forget_note", { "key" => key }, call_id:)
    end
end
