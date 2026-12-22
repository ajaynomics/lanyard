require "test_helper"
require "zip"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# The owner's export of a workspace (WorkspaceExportJob): each of its
# assistants' threads, notes, documents and calendar items as files in one
# zip, kept for a day, and its link mailed to the owner. Nothing of another
# workspace's, and no key, password or token, ever goes in it.
class WorkspaceExportJobTest < ActiveJob::TestCase
  include AgentTestHelper, CaldavTestHelper, ActionMailer::TestHelper

  SECRET = "sk-ant-api03-made-up-export-key-0000".freeze

  setup do
    @owner = create_user(name: "Marco")
    @workspace = Workspace.make(name: "Home", owner: @owner)
    @agent = @owner.start_agent("Maya", workspace: @workspace)
    @agent.update!(instructions: "Keep my week tidy.")
    @agent.memory_lines.remember("dentist", "Mondays.")
    @agent.memory_lines.remember("dentist", "Fridays only.")
    @agent.memory_lines.remember("gate", "4512")
    @agent.memory_lines.forget("gate")
    @agent.documents.create!(title: "Trip plan").tap { it.revise("# Lisbon\n\nDay 1", by: "person") }
    @agent.conversation.messages.create!(entry_key: "e1", entry_id: 1, role: "user", content: "Book the dentist.")
    @agent.conversation.messages.create!(entry_key: "e2", entry_id: 2, role: "assistant", content: "Booked for Friday.")
    @agent.conversation.messages.create!(entry_key: "e3", entry_id: 3, role: "toolResult", tool_name: "read_page", content: "tool output")
    @workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => SECRET })

    install_caldav(username: "maya-1", password: "made-up-app-password")
    @agent.update!(caldav_username: "maya-1", caldav_password: "made-up-app-password")
    caldav_put "calendar", "dentist", <<~ICS
      BEGIN:VCALENDAR
      VERSION:2.0
      PRODID:-//test//EN
      BEGIN:VEVENT
      UID:dentist
      DTSTART:20261211T150000Z
      SUMMARY:Dentist
      END:VEVENT
      END:VCALENDAR
    ICS

    other = create_user(name: "Robin")
    other.agents.sole.memory_lines.remember("secret-plan", "Robin's own note")
    other.agents.sole.conversation.messages.create!(entry_key: "r1", entry_id: 1, role: "user", content: "Robin's own thread")
  end

  teardown { remove_caldav }

  test "it zips each assistant's threads, notes, documents and calendar items as files, and mails the owner the link" do
    with_setting(:mail, :smtp_address, "smtp.example.com") do
      perform_enqueued_jobs(except: WorkspaceExportExpiryJob) { WorkspaceExportJob.perform_later(@workspace) }
    end

    files = zipped(@workspace.reload)
    folder = "maya-#{@agent.id}"
    assert_equal "Keep my week tidy.", files.fetch("#{folder}/instructions.md")
    assert_equal "Fridays only.", files.fetch("#{folder}/notes/dentist.md"), "each note as its memory holds it now"
    assert_not files.key?("#{folder}/notes/gate.md"), "a note it forgot is not exported"
    assert_equal "# Lisbon\n\nDay 1", files.fetch("#{folder}/documents/#{@agent.documents.sole.id}-trip-plan.md")
    thread = files.fetch("#{folder}/threads/#{@agent.conversation.id}.md")
    assert_match "Book the dentist.", thread
    assert_match "Booked for Friday.", thread
    assert_no_match "tool output", thread, "what a tool read is not her words"
    assert_match "SUMMARY:Dentist", files.fetch("#{folder}/calendar/calendar/dentist.ics")

    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ "marco@example.com" ], mail.to
    token = mail.body.to_s[%r{/exports/(\S+)}, 1]
    assert_equal @workspace, Workspace.find_by_token_for(:export, token), "the mail carries the download link"
    assert_no_match(/agent|\bAI\b|—/, mail.body.to_s + mail.subject)
  end

  test "an install with no mail server still zips it, and mails nothing" do
    with_setting(:mail, :smtp_address, nil) do
      perform_enqueued_jobs(except: WorkspaceExportExpiryJob) { WorkspaceExportJob.perform_later(@workspace) }
    end

    assert zipped(@workspace.reload).key?("maya-#{@agent.id}/instructions.md")
    assert_empty ActionMailer::Base.deliveries
  end

  test "nothing of another workspace's, and no key or password, is in it" do
    WorkspaceExportJob.perform_now(@workspace)

    bytes = zipped(@workspace.reload).values.join
    [ "Robin's own", SECRET, "made-up-app-password", "maya-1" ].each { assert_not_includes bytes, it }
    assert_equal [ "maya-#{@agent.id}", "contacts.csv" ], zipped(@workspace).keys.map { it.split("/").first }.uniq
  end

  test "a calendar that doesn't answer leaves a note saying so, and the rest is still there" do
    stub_request(:any, /caldav\.example\.com/).to_return(status: 503)

    report = assert_error_reported(DurableAssistants::Caldav::Error) do
      WorkspaceExportJob.perform_now(@workspace)
    end
    assert report.handled?

    files = zipped(@workspace.reload)
    assert_match "calendar", files.fetch("maya-#{@agent.id}/calendar/not-included.txt")
    assert_equal "Fridays only.", files.fetch("maya-#{@agent.id}/notes/dentist.md")
  end

  test "a document or note named with a path stays inside its own folder when unzipped" do
    @agent.memory_lines.new(kind: "note", key: "../../../escape", body: "Climbed out.").save!(validate: false) # a key from before the key rule
    document = @agent.documents.sole
    filename = Document.instance_method(:filename)
    Document.define_method(:filename) { "../x.txt" }

    WorkspaceExportJob.perform_now(@workspace)

    files = zipped(@workspace.reload)
    folder = "maya-#{@agent.id}"
    assert_equal "# Lisbon\n\nDay 1", files.fetch("#{folder}/documents/#{document.id}-x.txt")
    assert_equal "Climbed out.", files.fetch("#{folder}/notes/escape.md")
    files.except("contacts.csv").each_key { assert File.expand_path(it, "/unzipped").start_with?("/unzipped/#{folder}/"), "#{it} leaves its folder" }
  ensure
    Document.define_method(:filename, filename)
  end

  test "its zip is gone a day later" do
    WorkspaceExportJob.perform_now(@workspace)
    assert @workspace.reload.export.attached?

    travel 24.hours + 1.minute do
      perform_enqueued_jobs
    end
    assert_not @workspace.reload.export.attached?
    assert_equal 0, ActiveStorage::Blob.count
  end

  private
    def zipped(workspace)
      files = {}
      Zip::File.open_buffer(workspace.export.download) do |zip|
        zip.entries.reject(&:directory?).each { files[it.name] = zip.read(it).force_encoding(Encoding::UTF_8) }
      end
      files
    end
end
