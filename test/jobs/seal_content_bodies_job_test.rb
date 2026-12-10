require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Messages, notes and Telegram posts written as plaintext before sealing are
# sealed by this job, 500 rows at a time, so a large install is never locked
# for long. Until it finishes, an install holds both kinds of row, and reads
# each the same (EncryptsContent).
class SealContentBodiesJobTest < ActiveJob::TestCase
  include AgentTestHelper

  setup do
    @agent = create_user(name: "Sam").agents.sole
    @conversation = create_conversation(@agent)
    @bot = @agent.create_telegram_bot!(vault_entry: "Desk bot")
  end

  test "a mix of sealed rows and plaintext rows from before reads back the same, in lists and mail too" do
    sealed = said(1, "[Concourse mail from peer/one] Hello", thinking: "Sealed reasoning", calls: [ { "text" => "Sealed output" } ], sender: "Kim")
    plain = said(2, "[Concourse mail from peer/two] Hi", thinking: "Plain reasoning", calls: [ { "text" => "Plain output" } ], sender: "Sam")
    from_before(plain, content: "[Concourse mail from peer/two] Hi", thinking: "Plain reasoning", calls: [ { "text" => "Plain output" } ].to_json, sender: "Sam")
    notes = [ @agent.notes.create!(key: "sealed", body: "Sealed note"), @agent.notes.create!(key: "plain", body: "made-up") ]
    from_before(notes.last, body: "Plain note")
    posts = [ post(1, "Kim", "Sealed post"), post(2, "made-up", "made-up") ]
    from_before(posts.last, sender: "Sam", text: "Plain post")
    assert sealed?(raw(sealed, :content))
    assert_not sealed?(raw(plain, :content))

    assert_equal [ [ "[Concourse mail from peer/one] Hello", "Sealed reasoning", [ { "text" => "Sealed output" } ], "Kim" ],
      [ "[Concourse mail from peer/two] Hi", "Plain reasoning", [ { "text" => "Plain output" } ], "Sam" ] ],
      @conversation.messages.order(:id).map { [ it.content, it.thinking, it.calls, it.sender ] }
    assert_equal [ sealed, plain ], @conversation.messages.concourse_mail.order(:id).to_a
    assert_equal "[Concourse mail from peer/two] Hi", @agent.conversations.with_preview.find(@conversation.id).preview
    assert_equal [ "Sealed note", "Plain note" ], @agent.notes.order(:id).map(&:body)
    assert_equal [ [ "Kim", "Sealed post" ], [ "Sam", "Plain post" ] ], @bot.messages.order(:id).map { [ it.sender, it.text ] }
  end

  test "seals 500 rows a run, then the next table, until none are left, and a second pass changes nothing" do
    Message.insert_all((1..501).map { { conversation_id: @conversation.id, entry_key: it.to_s, entry_id: it, role: "user" } })
    Message.update_all("content = 'Hello ' || entry_id, list_preview = NULL, concourse_mail = NULL") # as rows from before
    note = @agent.notes.create!(key: "lunch", body: "made-up")
    from_before(note, body: "Sam likes noon")
    telegram = post(1, "made-up", "made-up")
    from_before(telegram, sender: "Kim", text: "Running late")
    ids = Message.order(:id).ids

    SealContentBodiesJob.perform_now

    assert_equal ids.first(500), ids.select { sealed?(raw(Message.new(id: it), :content)) }
    assert_enqueued_with job: SealContentBodiesJob, args: [ "Message", ids[499] ]

    run_until_done
    assert ids.all? { sealed?(raw(Message.new(id: it), :content)) }
    assert_equal (1..501).map { "Hello #{it}" }, Message.order(:id).map(&:content)
    assert_equal [ [ true, false ] ], Message.distinct.pluck(:list_preview, :concourse_mail)
    assert sealed?(raw(note, :body))
    assert_equal "Sam likes noon", note.reload.body
    assert [ :sender, :text ].all? { sealed?(raw(telegram, it)) }
    assert_equal [ "Kim", "Running late" ], telegram.reload.then { [ it.sender, it.text ] }

    stored = everything
    perform_enqueued_jobs(only: SealContentBodiesJob) { SealContentBodiesJob.perform_now }
    assert_equal stored, everything
    assert_no_enqueued_jobs(only: SealContentBodiesJob)
  end

  test "on a database with nothing from before, a run changes nothing and queues nothing" do
    said(1, "Hello")
    @agent.notes.create!(key: "lunch", body: "Sam likes noon")
    post(1, "Kim", "Running late")
    stored = everything

    SealContentBodiesJob.perform_now

    assert_equal stored, everything
    assert_no_enqueued_jobs(only: SealContentBodiesJob)
  end

  test "a sealed value stays as it is, an empty one reads back empty, no value stays none, and marks come from the words" do
    kept = said(1, "Already sealed")
    stored = raw(kept, :content)
    empty = said(2, "")
    from_before(empty, content: "")
    mail = said(3, "[Concourse mail from example/desk] Hello")
    from_before(mail, content: "[Concourse mail from example/desk] Hello", list_preview: nil, concourse_mail: nil)
    blank = said(4, "  ", role: "assistant")
    from_before(blank, content: "  ", list_preview: nil, concourse_mail: nil)
    marked = said(5, "Yes", role: "assistant")
    from_before(marked, content: "Yes", list_preview: false, concourse_mail: false)

    perform_enqueued_jobs(only: SealContentBodiesJob) { SealContentBodiesJob.perform_later }

    assert_equal [ stored, nil ], [ raw(kept, :content), raw(kept, :thinking) ]
    assert_equal "", empty.reload.content
    assert_equal [ [ true, true ], [ false, false ], [ false, false ] ],
      [ mail, blank, marked ].map { it.reload.then { [ it.list_preview, it.concourse_mail ] } }
  end

  private
    def said(entry, content, role: "user", **columns)
      @conversation.messages.create!(entry_key: entry.to_s, entry_id: entry, role: role, content: content, **columns)
    end

    def post(id, sender, text) = @bot.messages.create!(chat_id: -1, message_id: id, sender: sender, text: text, sent_at: Time.current)

    # Written as a row from before sealing was: plaintext, straight to the table.
    def from_before(record, **columns)
      record.class.where(id: record.id).update_all([ columns.keys.map { "#{it} = ?" }.join(", "), *columns.values ])
    end

    def raw(record, column)
      record.class.connection.select_value("SELECT #{column} FROM #{record.class.table_name} WHERE id = #{record.id.to_i}")
    end

    def everything
      { "messages" => %w[ content thinking calls sender list_preview concourse_mail ], "notes" => %w[ body ], "telegram_messages" => %w[ sender text ] }
        .to_h { |table, columns| [ table, Message.connection.select_rows("SELECT #{columns.join(", ")} FROM #{table} ORDER BY id") ] }
    end

    def sealed?(stored) = ActiveRecord::Encryption::Encryptor.new.encrypted?(stored)

    # The runs enqueued so far, then those they enqueued, as Solid Queue runs them, until none is left.
    def run_until_done
      perform_enqueued_jobs(only: SealContentBodiesJob) while enqueued_jobs.any? { it[:job] == SealContentBodiesJob }
    end
end
