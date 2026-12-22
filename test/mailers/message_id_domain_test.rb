require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A Message-ID and SMTP HELO name the install's mail domain (config/mail.yml),
# never the host the app happens to run on; one a mailer chose itself stays as it is.
class MessageIdDomainTest < ActionMailer::TestCase
  include AgentTestHelper

  test "the welcome mail's Message-ID uses the install's mail domain" do
    with_mail_settings(domain: "mail.example.test", smtp_address: "smtp.example.test") do
      person = create_user
      mail = WelcomeMailer.welcome(person, person.agents.sole)
      mail.deliver_now

      assert mail.message_id.end_with?("@mail.example.test"), mail.message_id
    end
  end

  test "a Message-ID a mailer chose stays its own" do
    with_mail_settings(domain: "mail.example.test", smtp_address: "smtp.example.test") do
      agent = create_user.agents.sole
      mail = AgentMailer.message_from(agent, to: [ "robin@other.example.test" ], subject: "Hi", body: "Hello.", message_id: "chosen.1@elsewhere.example.test")
      mail.deliver_now

      assert_equal "chosen.1@elsewhere.example.test", mail.message_id
    end
  end

  test "when the install has no mail domain configured, delivery still assigns a valid Message-ID" do
    with_mail_settings(domain: nil, smtp_address: "smtp.example.test") do
      person = create_user
      mail = WelcomeMailer.welcome(person, person.agents.sole)
      mail.deliver_now

      assert_predicate mail.message_id, :present?
      assert_not mail.message_id.end_with?("@")
    end
  end

  test "smtp_settings uses the install's mail domain for SMTP HELO and omits blank domain without compacting credentials" do
    configured = DurableAssistants::Email.smtp_settings(smtp_address: "smtp.example.test", smtp_port: 587,
      smtp_user_name: "catchall", smtp_password: "synthetic", domain: "mail.example.test")
    assert_equal "mail.example.test", configured[:domain]
    assert_equal "catchall", configured[:user_name]

    blank = DurableAssistants::Email.smtp_settings(smtp_address: "smtp.example.test", smtp_port: 587,
      smtp_user_name: nil, smtp_password: nil, domain: "")
    assert_not blank.key?(:domain)
    assert blank.key?(:user_name)
    assert_nil blank[:user_name]
    assert blank.key?(:password)
    assert_nil blank[:password]
    assert_equal :plain, blank[:authentication]
  end

  private
    def with_mail_settings(values)
      settings = Rails.application.config.x.mail
      previous = settings.dup
      settings.merge!(values)
      yield
    ensure
      Rails.application.config.x.mail.replace(previous)
    end
end
