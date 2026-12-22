require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# The case: a self-serve owner texts or mails her assistant "my bank
# password is Hunter2!x9", or an auth code. Every way a person's words come
# in, the app's composer, a text, a mail (its subject too) or a call,
# reaches the agent whole (18 Dec: an auth code he pasted into a card and a mail arrived as [masked] twice; "undo the masking"). Nothing is masked
# anywhere now, and the log never holds it. The
# sidecar is a stand-in that keeps what it was sent and gives it back as the
# thread's entry.
class InboundWordsWholeTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  CELL = "14155550100"
  SECRET = "Hunter2!x9"
  SAID = "my bank password is #{SECRET}".freeze
  TOKEN = "t" * 40

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    stub_voipms
    @owner = create_user(name: "Robin")
    @owner.personal_workspace.update!(self_serve: true)
    @owner.update!(username: "robin")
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

  test "a text from the owner's phone reaches the thread and the model whole" do
    with_setting(:voipms, :sms_token, TOKEN) do
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) do
        get text_webhook_path(TOKEN, id: "900", from: CELL, to: @assistant.phone_number, message: SAID)
      end
    end
    assert_response :success

    assert_whole
  end

  test "mail from the owner's address reaches the thread and the model whole" do
    receive_inbound_email_from_mail(from: @owner.email, to: @assistant.email_address, subject: "Bank", body: SAID)

    assert_whole
  end

  test "mail whose subject holds it reaches the thread and the model whole" do
    receive_inbound_email_from_mail(from: @owner.email, to: @assistant.email_address, subject: SAID, body: "As the subject says.")

    assert_whole
  end

  test "what the owner types in the app reaches the thread and the model whole" do
    @conversation.submit(SAID, request_id: "typed:1", author: @owner, typed: true)

    assert_whole
  end

  test "what a caller says on a call reaches the thread and the model whole" do
    @conversation.receive(SAID, from: Agent::VoiceCall::FROM, via: Agent::VoiceCall::VIA, request_id: "call:1")

    assert_whole
  end

  private
    def assert_whole
      sent = @told.sole["content"]
      assert_match SAID, sent, "what the sidecar was sent, the model's input"
      assert_no_match "[masked]", sent

      @conversation.sync!
      assert_match SAID, @conversation.messages.where(role: "user").sole.content, "the thread"

      assert_no_match SECRET, @log.string, "the log"
    end
end
