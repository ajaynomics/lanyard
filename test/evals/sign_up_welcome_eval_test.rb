require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "support/outbound"

# Eval row 1, sign-up (Core's part), main's contract: her mobile confirmed and
# her number on, the new agent texts her the code, then its hello in two texts
# at least five seconds apart, each one plain SMS with no STOP and no link at
# all (no /c/ route exists); and one welcome email from her own address at the install's mail domain,
# naming the account rep and support, with no dev host (lanyard.example.com) and no phone number but
# her own. Nothing goes to anyone else.
class SignUpWelcomeEvalTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, EmailTestHelper, EvalOutbound, ActiveJob::TestHelper

  MOBILE = "6045550199"
  REP, SUPPORT = "Tomas", "support@example.com"

  setup do
    install_voipms_settings
    install_email_settings
    Rails.application.config.x.mail[:domain] = "x.test"
    record_outbound
    @delivers = ApplicationMailer.method(:delivers?)
    ApplicationMailer.define_singleton_method(:delivers?) { true }
    @user = create_user(name: "Robin Lee", email: "robin@example.com")
    @agent = @user.agents.sole
    @agent.workspace.update!(self_serve: true)
    @agent.update!(name: "Jane")
    @agent.update_column(:phone_number, "4165550123")
  end

  teardown do
    ApplicationMailer.define_singleton_method(:delivers?, @delivers)
    stop_recording_outbound
    remove_voipms_settings
    remove_email_settings
  end

  test "after the code, two hello texts five seconds apart, each one plain SMS to her; one welcome email naming only her own number" do
    sign_up
    plain = lambda do |body|
      body.length <= 70 && DurableAssistants::Voipms.send(:gsm7?, body) && !body.match?(/STOP/i) &&
        !body.match?(%r{https?://|www\.|\.\w{2,}/})
    end
    code = { to: MOBILE, body: ->(body) { plain.(body) && body.include?(@user.approval_phone.code.to_s) } }
    hello = { to: MOBILE, body: plain }
    assert_outbound sms: [ code, hello, hello ], mail: [ welcome_mail ]
    first, second = sent_texts.drop(1)
    assert_operator second.at - first.at, :>=, Agent::Welcome::APART, "the hello's texts five seconds apart"
  end

  test "a signed Gmail link whose token holds ten digits names no phone number in the welcome" do
    token_for = Agent::GmailConnect.method(:token_for)
    Agent::GmailConnect.define_singleton_method(:token_for) { |agent| "Zq0913956270xY#{token_for.(agent)}" }
    sign_up

    body = sent_mail.sole.body.to_s
    assert_match "/Zq0913956270xY", body, "the link holds the digits"
    assert welcome_mail[:body].(body), body
  ensure
    Agent::GmailConnect.define_singleton_method(:token_for, token_for)
  end

  private
    # One welcome email from her own address at the install's mail domain, naming the rep and support, with no dev host and no phone
    # number but her own.
    def welcome_mail
      { to: @user.email, from: ->(from) { from == @agent.email_address.to_s && from.end_with?("@x.test") },
        body: ->(body) { body.include?(REP) && body.include?(SUPPORT) && !body.match?(/lanyard\.example\.com/) &&
                          body.scan(PHONE).uniq == [ "(416) 555-0123" ] } }
    end

    # A phone number as the welcome prints one, (416) 555-0123, or written as 416-555-0123, 416.555.0123 or
    # 4165550123, standing alone: not ten digits inside a link's token, which runs on in letters, - and _.
    PHONE = /(?<![\w-])(?:\(\d{3}\) ?|\d{3}[ .-]?)\d{3}[ .-]?\d{4}(?![\w-])/

    # Signing up as production does: her mobile asked for and confirmed with its code, then the five-second gap.
    def sign_up
      with_setting(:app, :account_rep_name, REP) do
        # The hello's second text waits APART in its job (Agent::Welcome#deliver_first): run it only once that has passed.
        second = ->(job) { job.is_a?(WelcomeJob) && job.arguments.last.try(:[], :second) }
        freeze_time
        perform_enqueued_jobs(except: second) do
          ApprovalPhone.ask(@user, MOBILE, agent: @agent)
          phone = @user.reload.approval_phone
          assert phone.confirm(phone.code)
        end
        travel Agent::Welcome::APART
        perform_enqueued_jobs
      end
    end
end
