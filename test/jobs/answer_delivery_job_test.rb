require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# Her answer back by email (Conversation::AnswerBack) is her words to a person.
# A server that took it and then went quiet (Net::ReadTimeout) may have
# delivered it, so it is never handed over again: the lost answer is reported
# (GlitchTip), not sent twice. A server that never opened a connection
# (Net::OpenTimeout) took nothing, so it is tried again under the same
# Message-ID. The app's own notices keep MailDeliveryJob's retry
# (MailDeliveryJobTest).
class AnswerDeliveryJobTest < ActiveJob::TestCase
  include AgentTestHelper
  include EmailTestHelper

  MAIL = "alice@example.com"

  # A mail server that fails the first time with `problem`, then takes the
  # mail into Action Mailer's test deliveries. It opens no connection.
  class FlakyServer
    cattr_accessor :problem
    cattr_accessor :tried, default: []

    def initialize(settings) = @settings = settings

    def deliver!(mail)
      tried << mail.message_id
      raise problem if tried.one? && problem
      ActionMailer::Base.deliveries << mail
    end
  end
  ActionMailer::Base.add_delivery_method :flaky_server, FlakyServer unless ActionMailer::Base.delivery_methods.key?(:flaky_server)

  setup do
    install_email_settings
    ActionMailer::Base.deliveries.clear
    FlakyServer.tried, FlakyServer.problem = [], nil
    @delivery_method = AgentMailer.delivery_method
    AgentMailer.delivery_method = :flaky_server
    @agent = create_user(name: "Alice").agents.sole
    @conversation = create_conversation(@agent)
  end

  teardown do
    AgentMailer.delivery_method = @delivery_method
    remove_email_settings
  end

  test "her answer by email that the server took and then went quiet on is reported, never handed over again" do
    FlakyServer.problem = Net::ReadTimeout
    answer_back "On it: the quote goes Friday."

    report = assert_error_reported(Net::ReadTimeout) { run_queued_mail }
    assert_equal 1, FlakyServer.tried.size, "handed over once"
    assert_empty queued_mail, "not queued again"
    assert_empty ActionMailer::Base.deliveries
    assert FlakyServer.tried.sole.start_with?("#{report.context[:job_id]}@"), "the report names its Message-ID: #{report.context}"
  end

  test "her answer by email whose server never opened is tried again later, under the same Message-ID" do
    FlakyServer.problem = Net::OpenTimeout
    answer_back "On it: the quote goes Friday."

    run_queued_mail
    assert_empty ActionMailer::Base.deliveries
    run_queued_mail
    assert_equal [ [ MAIL ] ], ActionMailer::Base.deliveries.map(&:to)
    assert_equal 1, FlakyServer.tried.uniq.size, "the retry is the same mail: #{FlakyServer.tried}"
    assert_empty queued_mail
  end

  test "a needs-you notice that times out the same way is still tried again" do
    FlakyServer.problem = Net::ReadTimeout
    card = @conversation.invocations.create!(task_id: "7", call_id: "notice", tool_name: "send_email", arguments: {}, digest: "d")
    AgentMailer.needs_you(card, to: MAIL).deliver_later

    run_queued_mail
    run_queued_mail
    assert_equal [ [ MAIL ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  private
    def answer_back(words)
      request_id = "email:#{@agent.id}:q1@example.com"
      @conversation.submissions.create!(request_id:, input_digest: "d", payload_digest: "d", definition_digest: "d",
        answer_back: { "via" => "Email", "to" => MAIL, "subject" => "Quote", "message_id" => "q1@example.com" })
      @conversation.messages.create!(entry_key: "e1", entry_id: 1, role: "user", content: "And the quote?", request_id:)
      @conversation.messages.create!(entry_key: "e2", entry_id: 2, role: "assistant", content: words)
      perform_enqueued_jobs(only: AnswerBackJob) { @conversation.answer_back }
    end

    # Every queued mail, whichever mailer's delivery job carries it.
    def queued_mail = enqueued_jobs.select { it["job_class"].safe_constantize.then { |job| job && job <= ActionMailer::MailDeliveryJob } }

    def run_queued_mail
      assert_equal 1, queued_mail.size, "after #{FlakyServer.tried.size} tries, queued: #{enqueued_jobs.map { it["job_class"] }}"
      job = queued_mail.sole
      clear_enqueued_jobs
      ActiveJob::Base.execute(job)
    end
end
