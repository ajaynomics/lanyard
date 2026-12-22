require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# The canvas's tools, through the ledger as the sidecar calls them. The
# agent's own scratch space: nothing asks the person first but a delete.
class Tool::DocumentToolsTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @maya = create_user(name: "Maya")
    @agent = @maya.agents.sole
    @conversation = create_conversation(@agent)
  end

  test "every agent has them, and none asks first" do
    names = @conversation.definition[:tools].pluck(:name)
    %w[ write_document edit_document read_document ].each do |name|
      assert_includes names, name
      assert_nil @conversation.tool(name).asks
    end
  end

  test "switched off for one agent, they are gone from its next message" do
    @agent.switch_tool("write_document", false)

    assert_not_includes @agent.reload.conversation.definition[:tools].pluck(:name), "write_document"
    assert_includes @agent.conversation.definition[:tools].pluck(:name), "edit_document"
  end

  test "write_document makes a document, and writing the same title again replaces its body" do
    written = call("write_document", { "title" => "Packing list", "body" => "- passport\n- charger\n" })
    assert_equal "done", written[:status]
    document = @agent.documents.sole
    assert_equal({ document_id: document.id, title: "Packing list", kind: "markdown", version: 1 }, written[:result])

    call("write_document", { "title" => "Packing list", "body" => "puts 1", "kind" => "code", "language" => "ruby" }, call_id: "c2")
    assert_equal [ "puts 1", "code", "ruby", 2 ], document.reload.then { [ it.body, it.kind, it.language, it.number ] }

    call("write_document", { "title" => "Packing", "body" => "puts 1", "document_id" => document.id }, call_id: "c3")
    assert_equal [ "Packing", 2 ], [ document.reload.title, document.number ]
  end

  test "edit_document applies targeted edits, or refuses saying which find failed" do
    document = @agent.documents.create!(title: "Packing list").tap { it.revise("- passport\n- charger\n- charger cable\n", by: "agent") }

    edited = call("edit_document", { "document_id" => document.id, "edits" => [ { "find" => "passport", "replace" => "passports" } ] })
    assert_equal 2, edited[:result][:version]
    assert_equal "- passports\n- charger\n- charger cable\n", document.reload.body

    refused = call("edit_document", { "document_id" => document.id, "edits" => [ { "find" => "charger", "replace" => "adapter" } ] }, call_id: "c2")
    assert refused[:isError]
    assert_equal "No edits applied. \"charger\" is in Packing list 2 times. Include more of the text around it so it matches once.", refused[:result][:error]

    invalid = call("edit_document", { "document_id" => document.id, "edits" => [ { "find" => "", "replace" => "x" } ] }, call_id: "c3")
    assert invalid[:isError]
    assert_match(/Invalid arguments/, invalid[:result][:error])
  end

  test "read_document lists the documents, reads one with or without line numbers, and has then seen it" do
    document = @agent.documents.create!(title: "Notes").tap { it.revise("one\ntwo\n", by: "agent") }
    document.revise("one\ntwo\nthree\n", by: "person")

    listed = call("read_document", {})[:result][:documents]
    assert_equal [ [ document.id, "Notes", 2 ] ], listed.map { it.values_at(:document_id, :title, :version) }
    assert_includes @agent.documents.changed_since_seen, document.reload, "a list is not a read"

    read = call("read_document", { "document_id" => document.id, "line_numbers" => true }, call_id: "c2")[:result]
    assert_equal "1\tone\n2\ttwo\n3\tthree\n", read[:body]
    assert_not_includes @agent.documents.changed_since_seen, document.reload
  end

  test "another agent's document is not found" do
    other = create_user(name: "Robin").agents.sole.documents.create!(title: "Secret").tap { it.revise("x", by: "agent") }

    outcome = call("read_document", { "document_id" => other.id })

    assert outcome[:isError]
    assert_empty @agent.documents
  end

  test "list_documents asks nobody and delete_document asks every time; both are looked up, so no agent declares more tools" do
    definition = @conversation.definition
    assert_nil @conversation.tool("list_documents").asks
    assert_equal :approval, @conversation.tool("delete_document").asks
    assert Tool::DeleteDocument.every_time?
    assert_not Tool::DeleteDocument.even_approving_everything?, "Approve everything covers it"
    %w[ list_documents delete_document ].each do |name|
      assert_includes definition[:lookup].pluck(:name), name
      assert_not_includes definition[:tools].pluck(:name), name
    end
    assert_equal %w[ ask_person current_time edit_document forget_note list_notes list_routines read_document remember_note remove_routine write_document ],
      definition[:tools].pluck(:name).sort, "what every agent declares, the core"
  end

  test "list_documents lists the agent's own documents newest first, with their size, a title filter and a limit" do
    plan = @agent.documents.create!(title: "Trip plan").tap { it.revise("Day 1", by: "agent") }
    packing = @agent.documents.create!(title: "Packing list").tap { it.revise("- hat\n- passport", by: "agent") }
    @agent.documents.create!(title: "Old trip notes").tap { it.revise("x", by: "agent") }.update_columns(updated_at: 1.day.ago)
    plan.update_columns(updated_at: 1.hour.ago)
    create_user(name: "Robin").agents.sole.documents.create!(title: "Robin's trip").tap { it.revise("y", by: "agent") }

    listed = call("list_documents", {})[:result][:documents]
    assert_equal [ "Packing list", "Trip plan", "Old trip notes" ], listed.pluck(:title)
    assert_equal({ document_id: packing.id, title: "Packing list", updated_at: packing.reload.updated_at.iso8601, size: 16 }, listed.first)

    assert_equal [ "Trip plan", "Old trip notes" ], call("list_documents", { "title" => "TRIP" }, call_id: "c2")[:result][:documents].pluck(:title)
    assert_equal [ "Packing list" ], call("list_documents", { "limit" => 1 }, call_id: "c3")[:result][:documents].pluck(:title)
    assert_equal [], call("list_documents", { "title" => "100%_" }, call_id: "c4")[:result][:documents]
  end

  test "list_documents matches a title in any language's case, a batch at a time" do
    @agent.documents.create!(title: "ÉTÉ plans")
    # Timestamps written as a record writes them: SQLite's own clock keeps fewer digits.
    Document.insert_all!((1..ContentSearch::BATCH).map { { agent_id: @agent.id, title: "Note #{it}", created_at: Time.current, updated_at: Time.current } })

    first = call("list_documents", { "title" => "été" })[:result]
    assert_empty first[:documents]
    before = first[:more][/before: ([\d-]+)/, 1]
    assert_equal [ "ÉTÉ plans" ], call("list_documents", { "title" => "été", "before" => before }, call_id: "c2")[:result][:documents].pluck(:title)
  end

  test "list_documents goes on with a title search exactly where it stopped, the latest change first, across batches" do
    edited = @agent.documents.create!(title: "Trip 0")
    start = Time.utc(2026, 1, 1)
    # Ids rise while changes are shuffled, so neither order is the other.
    Document.insert_all!((1..ContentSearch::BATCH + 100).map do |n|
      { agent_id: @agent.id, title: n.odd? ? "Trip #{n}" : "Note #{n}", updated_at: start + (n * 7 % 600).minutes, created_at: start }
    end)
    edited.update_columns(updated_at: start + 1.day)
    matches = @agent.documents.select { it.title.start_with?("Trip") }.sort_by { [ it.updated_at, it.id ] }.reverse.map(&:title)

    listed, before = [], nil
    10.times do |n|
      outcome = call("list_documents", { "title" => "trip", "limit" => 100, "before" => before }.compact, call_id: "c#{n}")
      assert_not outcome[:isError], outcome.to_json
      result = outcome[:result]
      assert_operator result[:documents].size, :<=, 100
      listed += result[:documents].pluck(:title)
      assert_equal "Trip 0", listed.first, "the one changed last comes first, though its id is the oldest" if n.zero?
      break unless (before = result[:more]&.[](/before: ([\d-]+)/, 1))
    end

    assert_equal matches, listed, "every match once, in the order of its last change"
  end

  test "delete_document deletes softly: gone from list, read and edit, and a person may restore it" do
    document = @agent.documents.create!(title: "Packing list").tap { it.revise("- hat", by: "agent") }

    deleted = allowed("delete_document", { "document_id" => document.id })
    assert_equal "done", deleted[:status], deleted.to_json
    assert_equal [ document.id, "Packing list" ], deleted[:result].values_at(:document_id, :title)
    assert_equal [ "agent", (document.reload.deleted_at + 30.days).iso8601 ], [ document.deleted_by, deleted[:result][:restorable_until] ]

    assert_empty call("list_documents", {}, call_id: "c2")[:result][:documents]
    assert_empty call("read_document", {}, call_id: "c3")[:result][:documents]
    assert call("read_document", { "document_id" => document.id }, call_id: "c4")[:isError]
    assert call("edit_document", { "document_id" => document.id, "edits" => [ { "find" => "hat", "replace" => "cap" } ] }, call_id: "c5")[:isError]
    assert allowed("delete_document", { "document_id" => document.id }, call_id: "c6")[:isError], "deleted once"
    assert_equal "- hat", document.body

    written = call("write_document", { "title" => "Packing list", "body" => "- cap" }, call_id: "c7")[:result]
    assert_not_equal document.id, written[:document_id], "its title is free for a new one"

    document.undelete
    assert_equal [ "Packing list (2)", "- hat", nil ], [ document.title, document.body, document.deleted_at ]
    assert_equal [ "Packing list", "Packing list (2)" ], call("list_documents", {}, call_id: "c8")[:result][:documents].pluck(:title).sort
  end

  test "delete_document waits for a person on a policy that asks, and deletes once allowed" do
    @agent.workspace.update!(approval_policy: "others")
    document = @agent.documents.create!(title: "Packing list").tap { it.revise("- hat", by: "agent") }

    assert_equal "waiting", call("delete_document", { "document_id" => document.id })[:status]
    assert_nil document.reload.deleted_at

    @conversation.invocations.find_by!(call_id: "c1").approve!(by: @maya)
    assert_equal "done", call("delete_document", { "document_id" => document.id })[:status]
    assert document.reload.deleted_at
  end

  test "an agent cannot delete a document outside its reach" do
    other = create_user(name: "Robin").agents.sole.documents.create!(title: "Secret").tap { it.revise("x", by: "agent") }

    outcome = allowed("delete_document", { "document_id" => other.id })

    assert outcome[:isError]
    assert_nil other.reload.deleted_at
  end

  private
    # A call that asks first, allowed by the person and made again.
    def allowed(tool, arguments, call_id: "c1")
      outcome = call(tool, arguments, call_id: call_id)
      return outcome unless outcome[:status] == "waiting"
      @conversation.invocations.find_by!(call_id: call_id).approve!(by: @maya)
      call(tool, arguments, call_id: call_id)
    end

    def call(tool, arguments, call_id: "c1")
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end
end
