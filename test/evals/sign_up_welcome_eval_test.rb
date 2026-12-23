require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "support/outbound"

# Eval row 1, sign-up (Core's part), main's contract: her mobile confirmed and
# her number on and the texting box ticked, the new agent texts her the code, one
# plain SMS with no STOP and no link at all (no /c/ route exists), then the one
# 10DLC confirmation (ruling 3, 16 Dec); and one welcome email from her own address at the install's mail domain,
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
    @user = create_user(name: "Robin Lee", email: "robin@example.com")
    @agent = @user.agents.sole
    @agent.workspace.update!(self_serve: true)
    @user.update!(username: "robin")
    @agent.update!(name: "Jane")
    @agent.update_column(:phone_number, "4165550123")
  end

  teardown do
    stop_recording_outbound
    remove_voipms_settings
    remove_email_settings
  end

  test "after the code, the one confirmation, to her; one welcome email naming only her own number" do
    sign_up
    plain = lambda do |body|
      DurableAssistants::Voipms.sms?(body) && DurableAssistants::Voipms.send(:gsm7?, body) && !body.match?(/STOP/i) &&
        !body.match?(%r{https?://|www\.|\.\w{2,}/})
    end
    code = { to: MOBILE, body: ->(body) { plain.(body) && body.include?(@user.approval_phone.code.to_s) } }
    # The 10DLC confirmation (Agent::Welcome::OPT_IN, ruling 3), saying STOP by design; the only text after the code.
    signed_up = { to: MOBILE, body: ->(body) { body == Agent::IncomingText.fill(Agent::Welcome::OPT_IN) } }
    assert_outbound sms: [ code, signed_up ], mail: [ welcome_mail ]
  end

  # Its connect link is /setup, the same for everyone: no signed token goes out in it.
  test "the welcome carries no signed Google link, and the only phone number in it is hers" do
    token_for = Agent::GmailConnect.method(:token_for)
    Agent::GmailConnect.define_singleton_method(:token_for) { |agent| "Zq0913956270xY#{token_for.(agent)}" }
    sign_up

    body = sent_mail.sole.body.to_s
    assert_no_match(/Zq0913956270xY/, body)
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

    # Signing up as production does: her mobile asked for, the box ticked, and confirmed with its code.
    def sign_up
      with_setting(:app, :account_rep_name, REP) do
        perform_enqueued_jobs do
          ApprovalPhone.ask(@user, MOBILE, agent: @agent, text_consent: true)
          phone = @user.reload.approval_phone
          assert phone.confirm(phone.code)
        end
      end
    end
end
