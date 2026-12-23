require "test_helper"
require "socket"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# When opening the SMTP TCP connection times out (Errno::ETIMEDOUT from
# Net::SMTP#tcp_socket at net/smtp.rb:658-660, or Net::OpenTimeout from
# Net::SMTP's open_timeout at net/smtp.rb:668-670), ApplicationMailer names
# the server's role (SMTP) instead of the host or port, clears the raw cause,
# and fails loudly through direct sends, and through MailDeliveryJob after its last try, instead of hanging.
class SmtpOpenTimeoutTest < ActiveJob::TestCase
  include AgentTestHelper
  include EmailTestHelper
  include PassboltTestHelper

  HOST = "smtp.example.test"
  PORT = 587

  setup do
    install_email_settings
    install_fake_passbolt(name: "Agent mailbox", uri: HOST)
    @saved_agent_delivery_method = AgentMailer.delivery_method
    @saved_workspace_delivery_method = WorkspaceMailer.delivery_method
    @saved_workspace_smtp_settings = WorkspaceMailer.smtp_settings
    AgentMailer.delivery_method = :smtp
    WorkspaceMailer.delivery_method = :smtp
    WorkspaceMailer.smtp_settings = { address: HOST, port: PORT, domain: "example.test", enable_starttls: :always }

    @user = create_user(name: "Alice")
    @agent = @user.agents.sole
    @account = @agent.create_mail_account!(address: "desk@example.test", smtp_host: HOST, smtp_port: PORT, vault_entry: "Agent mailbox")
  end

  teardown do
    AgentMailer.delivery_method = @saved_agent_delivery_method
    WorkspaceMailer.delivery_method = @saved_workspace_delivery_method
    WorkspaceMailer.smtp_settings = @saved_workspace_smtp_settings
    remove_fake_passbolt
    remove_email_settings
  end

  test "TCPSocket.open timing out with ETIMEDOUT raises Net::OpenTimeout naming SMTP, not the address, with cause cleared" do
    error = with_timed_out_tcp(HOST) do
      assert_raises(Net::OpenTimeout) do
        AgentMailer.message_from(@agent, to: [ "recipient@example.test" ], subject: "Booking", body: "Hello.").deliver_now
      end
    end

    assert_match(/\bSMTP\b/, error.message)
    assert_not_includes error.message, HOST
    assert_not_includes error.message, PORT.to_s
    assert_nil error.cause
  end

  test "Net::SMTP open_timeout firing raises Net::OpenTimeout naming SMTP, not the address, with cause cleared" do
    error = with_timed_out_tcp(HOST, error: Net::OpenTimeout.new("execution expired")) do
      assert_raises(Net::OpenTimeout) do
        AgentMailer.message_from(@agent, to: [ "recipient@example.test" ], subject: "Booking", body: "Hello.").deliver_now
      end
    end

    assert_match(/\bSMTP\b/, error.message)
    assert_not_includes error.message, HOST
    assert_not_includes error.message, PORT.to_s
    assert_nil error.cause
  end

  test "ETIMEDOUT once the session is open is left as it is: the message may have gone" do
    error = with_failing_session(Errno::ETIMEDOUT.new("read(2)")) do
      assert_raises(Errno::ETIMEDOUT) do
        AgentMailer.message_from(@agent, to: [ "recipient@example.test" ], subject: "Booking", body: "Hello.").deliver_now
      end
    end
    assert_not_kind_of Net::OpenTimeout, error
  end

  test "TLS failing while the session opens sent nothing: ApplicationMailer::NotOpened naming SMTP, not the address, cause cleared" do
    error = with_timed_out_tcp(HOST, error: OpenSSL::SSL::SSLError.new("certificate verify failed (hostname mismatch for #{HOST})")) do
      assert_raises(ApplicationMailer::NotOpened) do
        AgentMailer.message_from(@agent, to: [ "recipient@example.test" ], subject: "Booking", body: "Hello.").deliver_now
      end
    end

    assert_not_kind_of OpenSSL::SSL::SSLError, error
    assert_not Tool::SendsMailOnce::MAY_HAVE_GONE.any? { error.is_a?(it) }, "nothing went, so it is not looked for"
    assert AlarmMailerJob::TRANSIENT.any? { error.is_a?(it) }, "an alarm's mail rides it out, as it rode out the TLS error"
    assert_match(/\bSMTP\b/, error.message)
    assert_not_includes error.message, HOST
    assert_nil error.cause
  end

  test "MailDeliveryJob holds a mail when opening the SMTP connection times out the fifth time, and after three days fails loudly naming SMTP, not the address" do
    WorkspaceMailer.connect_link(@user.personal_workspace, "https://agents.example/connect/x", subject: "Connect Gmail").deliver_later
    error = with_timed_out_tcp(HOST) do
      5.times { run_queued_mail }
      assert_equal 1, queued_mail.size, "held"
      travel MailDeliveryJob::HELD_FOR + 1.minute
      assert_raises(Net::OpenTimeout) { run_queued_mail }
    end
    assert_empty queued_mail

    assert_match(/\bSMTP\b/, error.message)
    assert_not_includes error.message, HOST
    assert_not_includes error.message, PORT.to_s
    assert_nil error.cause
  end

  private
    def queued_mail = enqueued_jobs.select { it["job_class"] == "MailDeliveryJob" }

    def run_queued_mail
      job = queued_mail.sole
      clear_enqueued_jobs
      ActiveJob::Base.execute(job)
    end

    # A session that opened, whose delivery then fails: Net::SMTP#sendmail (Mail::SMTPConnection)
    # raising once the connection is open.
    def with_failing_session(error)
      opened = Net::SMTP.instance_method(:start)
      Net::SMTP.define_method(:start) { |*, **, &block| block ? block.call(self) : self }
      sending = Net::SMTP.instance_method(:sendmail)
      Net::SMTP.define_method(:sendmail) { |*| raise error }
      yield
    ensure
      Net::SMTP.define_method(:start, opened)
      Net::SMTP.define_method(:sendmail, sending)
    end

    def with_timed_out_tcp(expected_host, error: nil)
      original = TCPSocket.method(:open)
      TCPSocket.define_singleton_method(:open) do |host, port, *rest, **options|
        if host == expected_host
          raise(error || Errno::ETIMEDOUT.new("connect(2) for \"#{host}\" port #{port}"))
        end
        original.call(host, port, *rest, **options)
      end
      yield
    ensure
      TCPSocket.define_singleton_method(:open, original)
    end
end
