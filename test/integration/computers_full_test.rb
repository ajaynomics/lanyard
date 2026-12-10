require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/email_test_helper"

# At the install's cap on awake computers the platform refuses to wake hers
# (computers_busy). Never silent: her thread says so in the approved words, a
# message by text or email gets them back there, and each address on the
# install's alert list (ALERTS__EMAILS) gets one email; its admins
# (ACCESS__ADMINS) are not emailed for being admins.
class ComputersFullTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, EmailTestHelper, ActiveJob::TestHelper

  MOBILE = "6045550199"
  ALERTS = %w[ priya@example.com tomas@example.com ].freeze
  ADMINS = %w[ admin@example.com ].freeze
  TEXT = "I can't use my computer right now. Example has been told.".freeze
  EMAIL = "I can’t use my computer right now, and the Example team has been told.".freeze

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    @texts = stub_voipms
    @owner = create_user(name: "Owner", email: "owner@example.com")
    @agent = @owner.agents.sole
    @agent.workspace.update!(self_serve: true)
    @agent.update_columns(phone_number: "4165550123")
    @agent.create_computer!(provider: "sprites", state: "on")
    ApprovalPhone.create!(user: @owner, agent: @agent, number: MOBILE, confirmed_at: Time.current)
    @conversation = create_conversation(@agent)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 31, status: "placed" }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "error", failure: { reason: "computers_busy" } }.to_json)
    @delivers = ApplicationMailer.method(:delivers?)
    ApplicationMailer.define_singleton_method(:delivers?) { true }
    ActionMailer::Base.deliveries.clear
  end

  teardown do
    ApplicationMailer.define_singleton_method(:delivers?, @delivers)
    remove_voipms_settings
    remove_email_settings
    remove_sidecar_settings
  end

  test "at the cap, a text gets her words back by text, the thread says them, and the two on the alert list get exactly one email each, and the admins none" do
    at_the_cap do
      @conversation.receive("Plan my week", from: "Owner", via: "Text", request_id: "text:#{@agent.id}:1",
        answer_back: Conversation::AnswerBack.to(@agent, "Text", MOBILE))
      perform_enqueued_jobs(only: MailDeliveryJob) { full }

      assert_equal [ TEXT ], texts_in(@texts.select { it["dst"] == MOBILE })
      assert_operator TEXT.length, :<=, DurableAssistants::Voipms::GSM7_LIMIT
      assert TEXT.each_char.all? { DurableAssistants::Voipms::GSM7.include?(it) }, "one SMS of plain GSM-7"
      assert_equal 2, ActionMailer::Base.deliveries.size
      assert_equal ALERTS, ActionMailer::Base.deliveries.flat_map(&:to).sort
      assert_empty ADMINS & ActionMailer::Base.deliveries.flat_map(&:to), "admins are not emailed for being admins"
      assert_equal [ "Computers are full on Example" ], ActionMailer::Base.deliveries.map(&:subject).uniq
      assert_includes ActionMailer::Base.deliveries.first.body.decoded, "/conversations/#{@conversation.id}"

      assert_equal EMAIL, Conversation::Failure.sentence(@conversation.reload.failure)
      sign_in_via_ajent(subject: "sub-owner", email: "owner@example.com", name: "Owner")
      get conversation_path(@conversation)
      assert_select ".chat__status-text", text: EMAIL
      assert_no_match(/Stopped: I can/, response.body)
    end
  end

  test "at the cap, an email gets her words back by email, besides the alert list's two" do
    at_the_cap do
      back = Conversation::AnswerBack.to(@agent, "Email", @owner.email, subject: "Plan", message_id: "<plan@example.com>")
      @conversation.receive("Plan my week", from: "Owner", via: "Email", request_id: "email:#{@agent.id}:1", answer_back: back)
      perform_enqueued_jobs(only: MailDeliveryJob) { full }

      assert_equal [ *ALERTS, @owner.email ].sort, ActionMailer::Base.deliveries.flat_map(&:to).sort
      mail = ActionMailer::Base.deliveries.find { it.to == [ @owner.email ] }
      assert_equal "Re: Plan", mail.subject
      assert_equal EMAIL, mail.text_part.decoded
      assert_empty texts_in(@texts)
    end
  end

  test "at the cap with an empty alert list, nobody is emailed, admins included, and she still hears" do
    at_the_cap(alerts: []) do
      @conversation.receive("Plan my week", from: "Owner", via: "Text", request_id: "text:#{@agent.id}:1",
        answer_back: Conversation::AnswerBack.to(@agent, "Text", MOBILE))
      perform_enqueued_jobs(only: MailDeliveryJob) { full }

      assert_empty ActionMailer::Base.deliveries
      assert_equal [ TEXT ], texts_in(@texts.select { it["dst"] == MOBILE })
    end
  end

  private
    def at_the_cap(alerts: ALERTS, &)
      with_setting(:app, :name, "Example") do
        with_setting(:access, :admins, ADMINS) { with_setting(:alerts, :emails, alerts, &) }
      end
    end

    def full
      @conversation.reload.receive_frame(seq: 1, busy: true, tail: "", failure: nil)
      @conversation.reload.receive_frame(seq: 2, busy: false, tail: "", failure: "computers_busy")
    end
end
