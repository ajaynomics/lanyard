require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# The case: a self-serve owner texts or mails her assistant "my bank
# password is Hunter2!x9". Every way a person's words come in, the app's
# composer, a text, a mail (its subject too), Telegram or a call, is masked on
# its way in by one rule (Conversation.masked): the thread, what the model
# reads and the log never hold it. The sidecar is a stand-in that
# keeps what it was sent and gives it back as the thread's entry.
class InboundSecretsMaskedTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  CELL = "15555550100"
  SECRET = "Hunter2!x9" # made up, gitleaks:allow
  SAID = "my bank password is #{SECRET}".freeze
  TOKEN = "t" * 40

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    stub_voipms
    @owner = create_user(name: "Robin")
    @owner.personal_workspace.update!(self_serve: true)
    @assistant = @owner.agents.sole
    # The install's pool gives a self-serve assistant her number (Agent::PhonePool).
    @assistant.update_column(:phone_number, "6475550123")
    ApprovalPhone.create!(user: @owner, agent: @assistant, number: CELL, confirmed_at: Time.current)
    @conversation = create_conversation(@assistant)
    @told = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @told << JSON.parse(request.body)
      { status: 202, body: { id: @told.size, status: "queued" }.to_json } }
    # The sidecar's thread: each message it was sent, as its entry.
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return { {
      body: { entries: @told.each_with_index.map { |sent, index|
        { id: "e#{index}", entryId: index + 1, role: "user", content: sent["content"] } }, cursor: @told.size, more: false }.to_json } }
    @log = StringIO.new
    Rails.logger.broadcast_to(@capture = ActiveSupport::Logger.new(@log))
  end

  teardown do
    Rails.logger.stop_broadcasting_to(@capture)
    remove_email_settings
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "a text from the owner's phone reaches the thread, the model and the log masked" do
    with_setting(:voipms, :sms_token, TOKEN) do
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) do
        get text_webhook_path(TOKEN, id: "900", from: CELL, to: @assistant.phone_number, message: SAID)
      end
    end
    assert_response :success

    assert_masked
  end

  test "mail from the owner's address reaches the thread, the model and the log masked" do
    receive_inbound_email_from_mail(from: @owner.email, to: @assistant.email_address, subject: "Bank", body: SAID)

    assert_masked
  end

  test "mail whose subject holds it reaches the thread, the model and the log masked" do
    receive_inbound_email_from_mail(from: @owner.email, to: @assistant.email_address, subject: SAID, body: "As the subject says.")

    assert_masked
  end

  test "what the owner types in the app reaches the thread, the model and the log masked" do
    @conversation.submit(SAID, request_id: "typed:1", author: @owner, typed: true)

    assert_masked
  end

  test "what a caller says on a call reaches the thread, the model and the log masked" do
    @conversation.receive(SAID, from: Agent::VoiceCall::FROM, via: Agent::VoiceCall::VIA, request_id: "call:1")

    assert_masked
  end

  private
    def assert_masked
      sent = @told.sole["content"]
      assert_no_match SECRET, sent, "what the sidecar was sent, the model's input"
      assert_match "my bank password is #{SecretShapes::MASKED}", sent

      envelope = @conversation.submissions.sole
      assert_no_match SECRET, envelope.payload, "the envelope kept for a retry"

      @conversation.sync!
      thread = @conversation.messages.where(role: "user").sole.content
      assert_no_match SECRET, thread, "the thread"
      assert_match "my bank password is #{SecretShapes::MASKED}", thread

      assert_no_match SECRET, @log.string, "the log"
    end
end
