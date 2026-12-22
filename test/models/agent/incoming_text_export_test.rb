require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# EXPORT (or EXPORTER, in French) alone, texted from the owner's confirmed cell, read back or
# signed: her workspace's export starts, as its button starts it, and one text says where its
# link goes. Anyone else's, or one not read back, is a text for the thread. The approved words.
class Agent::IncomingTextExportTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include AgentTestHelper, VoipmsTestHelper

  OWNER = "6045550199"
  MAILED = "Desk: your export is on its way. We will email you a link. It also shows in Settings, under Your data. It works for 24 hours once you sign in."
  ON_PAGE = "Desk: your export is on its way. Its link will show in Settings, under Your data, for 24 hours."
  MAILED_FR = "Desk: votre exportation est en cours. Le lien arrive par courriel et dans Settings, sous Your data. Valide 24 h, connexion requise."
  ON_PAGE_FR = "Desk: votre exportation est en cours. Le lien sera dans Settings, sous Your data, valide 24 h."

  setup do
    @app_name, Rails.application.config.x.app[:name] = Rails.application.config.x.app[:name], "Desk"
    install_sidecar_settings
    install_voipms_settings
    @owner = create_user(name: "Olive")
    @agent = @owner.agents.sole
    @agent.update!(name: "Helper", phone_number: "6475550123")
    @workspace = @agent.workspace
    create_conversation(@agent)
    ApprovalPhone.create!(user: @owner, agent: @agent, number: OWNER, confirmed_at: Time.current)
    @forms = stub_voipms
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
  end

  teardown do
    Rails.application.config.x.app[:name] = @app_name
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "EXPORT from the owner's confirmed cell, read back, starts her workspace's export once and texts her where its link goes" do
    with_setting(:mail, :smtp_address, "smtp.example.test") do
      assert_enqueued_with(job: WorkspaceExportJob, args: [ @workspace ]) { deliver("Export.", id: 800) }
    end

    assert_equal 1, export_jobs.size
    assert_equal [ MAILED ], sent.map { it["message"] }
    assert_equal [ OWNER ], sent.map { it["dst"] }
    assert_empty @submissions, "her export is not a message for her thread"
  end

  test "EXPORTER gets the French reply, and an install without mail names only Settings, in either language" do
    with_setting(:mail, :smtp_address, "smtp.example.test") { deliver("exporter", id: 810) }
    with_setting(:mail, :smtp_address, nil) do
      deliver("EXPORT", id: 811)
      deliver("EXPORTER", id: 812)
    end

    assert_equal 3, export_jobs.size
    assert_equal [ MAILED_FR, ON_PAGE, ON_PAGE_FR ], sent.map { it["message"] }
    assert_empty @submissions
  end

  test "each reply is one SMS of plain GSM-7, even with an 18-character install name" do
    [ MAILED, ON_PAGE, MAILED_FR, ON_PAGE_FR ].each do |words|
      long = words.sub("Desk", "Durable Assistants")
      assert DurableAssistants::Voipms.sms?(long), "one SMS: #{long}"
      assert_operator long.length, :<=, 160
    end
  end

  test "the same EXPORT text twice starts one export and sends one reply" do
    2.times { deliver("EXPORT", id: 820) }

    assert_equal 1, export_jobs.size
    assert_equal 1, sent.size
    assert_empty @submissions
  end

  test "EXPORT from a member who isn't the owner, or a stranger, reaches the thread as an ordinary text and starts no export" do
    member = create_user(name: "Mara")
    @workspace.memberships.create!(user: member, role: "member")
    ApprovalPhone.create!(user: member, agent: @agent, number: "6045550142", confirmed_at: Time.current)

    deliver("EXPORT", from: "6045550142", id: 830)
    deliver("EXPORT", from: "2125550123", id: 831)

    assert_empty export_jobs
    assert_empty export_replies
    assert_equal 2, @submissions.size
  end

  test "EXPORT from the owner's number in a callback's words only, not read back, starts no export and reaches the thread" do
    deliver("EXPORT", id: 840, read_back: false)

    assert_empty export_jobs
    assert_empty export_replies
    assert_equal 1, @submissions.size
  end

  test "export within a sentence is an ordinary text" do
    deliver("Can you export my notes?", id: 850)

    assert_empty export_jobs
    assert_empty export_replies
    assert_equal 1, @submissions.size
  end

  test "EXPORT from an owner who texted STOP starts her export but texts her nothing" do
    @agent.stop_texts(OWNER)

    deliver("EXPORT", id: 860)

    assert_equal 1, export_jobs.size
    assert_empty sent
    assert @agent.reload.texts_stopped?(OWNER), "her number stays stopped"
    assert_empty @submissions
  end

  private
    def deliver(body, from: OWNER, id:, read_back: true)
      received = DurableAssistants::Voipms::Received.new(from:, to: @agent.phone_number, body:, at: Time.current)
      Agent::IncomingText.new(id:, received:, read_back:).deliver
    end

    def export_jobs = enqueued_jobs.select { it["job_class"] == "WorkspaceExportJob" }

    def sent = @forms.select { it["method"] == "sendSMS" }

    # A member's text may get "getting set up" back (Conversation#text_setting_up); never an export's words.
    def export_replies = sent.map { it["message"] }.select { it.to_s.include?("export") }
end
