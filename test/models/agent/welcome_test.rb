require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"
require_relative "../../test_helpers/email_test_helper"
require_relative "../../test_helpers/passbolt_test_helper"

# A new person's first agent says hi once it can text them (Agent::Welcome):
# its number on and their mobile confirmed, whichever comes last.
class Agent::WelcomeTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, EmailTestHelper, PassboltTestHelper, ActiveJob::TestHelper

  MOBILE = "6045550199"

  setup do
    install_voipms_settings
    @user = create_user(name: "Robin Lee", email: "robin@example.com")
    @agent = @user.agents.sole
    @forms = stub_voipms
    @delivers = ApplicationMailer.method(:delivers?)
    ApplicationMailer.define_singleton_method(:delivers?) { true }
    ActionMailer::Base.deliveries.clear
  end

  teardown do
    ApplicationMailer.define_singleton_method(:delivers?, @delivers)
    remove_voipms_settings
  end

  test "confirming the mobile has the agent text hi once, in one text, and email the person" do
    @agent.update_column(:phone_number, "4165550123")
    confirm_mobile

    hello = [ "Hi, I'm #{@agent.name}, your new assistant. Save this number.", "What should I take off your plate first?" ]
    assert_equal hello, sent.drop(1), "after the code, the hello in two texts"
    hello.each { assert_operator it.length, :<=, DurableAssistants::Voipms::SMS_LIMIT }
    assert_equal [ [ "4165550123", MOBILE ] ], @forms.map { it.values_at("did", "dst") }.uniq

    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ @user.email ], mail.to
    assert_equal "I'm #{@agent.name}, your new assistant", mail.subject
    body = mail.body.to_s
    assert_includes body, "Hi Robin,"
    assert_match(/^Text me at \(416\) 555-0123( or email \S+, whichever is easier)?\.$/, body)
    assert_includes body, "connect your Gmail and calendar"
    assert_match %r{/conversations/#{@agent.conversation.id}}, body
    assert_no_match(/account rep|STOP|unsubscribe/i, body)

    @user.approval_phone.update!(confirmed_at: nil)
    confirm_mobile
    @agent.take_ordered_number("4165550124")
    perform_enqueued_jobs
    assert_equal 1, sent.count { it.start_with?("Hi, I'm") }, "never twice"
    assert_equal 1, ActionMailer::Base.deliveries.size
  end

  test "an agent whose number comes after the mobile is confirmed says hi then" do
    confirm_mobile
    assert_empty sent, "no number yet: nothing texted, not even the code"
    assert_nil @user.reload.welcomed_at

    perform_enqueued_jobs { @agent.take_ordered_number("4165550123") }
    assert_equal [ "Hi, I'm #{@agent.name}, your new assistant. Save this number.", "What should I take off your plate first?" ], sent
  end

  test "the account rep is named, and reached only at the support address, never at their own address or number" do
    @agent.update_column(:phone_number, "4165550123")
    with_setting(:app, :account_rep_name, "Marco") do
      with_setting(:app, :account_rep_contact, "marco@example.org, or by text at (415) 555-0100") { confirm_mobile }
    end

    rep = ActionMailer::Base.deliveries.sole.body.to_s.lines.grep(/account rep/).join
    assert_equal "Marco, your account rep, will check in as needed. Reach Marco anytime at support@example.com.", rep.strip
    assert_no_match(/marco@example\.org|\(415\)/, ActionMailer::Base.deliveries.sole.body.to_s)
  end

  test "the email says what happens next, with her real number and address, and asks for the code while the cell isn't confirmed" do
    @agent.update_column(:phone_number, "4165550123")
    confirm_mobile
    body = ActionMailer::Base.deliveries.sole.body.to_s
    name, address = @agent.name, @agent.email_address

    assert_includes body, "What happens next"
    assert_includes body, "1. I’ll text you hello from (416) 555-0123. Reply to get started."
    assert_includes body, "2. To text me any time, reply in that thread or text (416) 555-0123."
    assert_includes body, "3. To email me, write to #{address}." if address
    assert_includes body, "Save my number and address so you’ll know it’s me." if address
    assert_includes body, "No hello text in a few minutes? Write to support@example.com."
    assert_no_match(/\{|\}|\bagent\b|\u2014/i, body, "no placeholder, no \"agent\", no em dash")
    assert_no_match(/texted you a code|Enter the code|setup page/, body, "confirmed: no code line")
    assert_no_match(/sign in with Google/, body, "no Gmail of hers to sign in to: no link")

    @user.update_columns(welcome_emailed_at: nil)
    @user.approval_phone.update!(confirmed_at: nil)
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }
    held = ActionMailer::Base.deliveries.last.body.to_s
    assert held.start_with?("My phone number is being set up. When it’s ready, I’ll text you a code."), held.inspect
  end

  # Held: no number was free, so the code goes only once /setup shows its box (ApprovalPhone#text_held_code).
  test "while the cell isn't confirmed and its code is held, the email says the code comes once her number is set up, and links her setup page" do
    install_email_settings
    ApprovalPhone.hold(@user, MOBILE, agent: @agent)
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }

    body = ActionMailer::Base.deliveries.sole.body.to_s
    assert_match(/\AMy phone number is being set up\. When it’s ready, I’ll text you a code\. Type it on your setup page, and I’ll text you hello\. Don’t share it with anyone\.\r?\nYour setup page: http:\/\/\S+\/setup\r?\n/, body)
    assert_no_match(/texted you a code/, body, "no code has gone yet")
    assert (address = @agent.email_address), "her own address"
    assert_match(/^What happens next\r?\n1\. To email me, write to #{Regexp.escape(address)}\.\r?\n\r?\n/, body, "only the email step, numbered 1")
    assert_match(/^Email me at #{Regexp.escape(address)}\. Once my number is ready, you can text me too\.\r?$/, body)
    assert_no_match(/Text me at/, body, "no number to text yet")
    assert_no_match(/text you hello from|To text me|Save my number|No hello text/, body, "no number yet: none of the phone's lines")
  ensure
    remove_email_settings
  end

  test "held, with no number and no address of her own, the email has no line saying how to reach her" do
    ApprovalPhone.hold(@user, MOBILE, agent: @agent)
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }

    body = ActionMailer::Base.deliveries.sole.body.to_s
    assert_nil @agent.email_address
    assert_no_match(/Text me at|Email me at/, body)
    assert_match(/^Hi Robin,\r?\n\r?\nFirst, connect your Gmail and calendar/, body)
  end

  # A cell outside the US and Canada (SignUp#abroad?): no code is held or texted, and her number may not have come yet.
  test "with no number yet and no code held, the email says to email her where she has an address, and nothing where she hasn't" do
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }
    body = ActionMailer::Base.deliveries.last.body.to_s
    assert_nil @agent.email_address
    assert_no_match(/Text me at|Email me at/, body)
    assert_match(/^Hi Robin,\r?\n\r?\nFirst, connect your Gmail and calendar/, body)

    install_email_settings
    @user.update_columns(welcome_emailed_at: nil)
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent.reload).email }
    body = ActionMailer::Base.deliveries.last.body.to_s
    assert_match(/^Email me at #{Regexp.escape(@agent.email_address)}\.\r?$/, body)
    assert_no_match(/Text me at|Once my number is ready/, body)
  ensure
    remove_email_settings
  end

  # Signed up self-serve with a cell outside +1 (SignUp#abroad?): no cell is kept, so none is texted, though she has a number.
  test "self-serve, no cell kept and her number on, the email says to email her and how to add a +1 cell" do
    install_email_settings
    @agent.workspace.update!(self_serve: true)
    @agent.update_column(:phone_number, "4165550123")
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent.reload).email }
    body = ActionMailer::Base.deliveries.sole.body.to_s
    address = @agent.email_address

    assert_match(/^Email me at #{Regexp.escape(address)}\. That reaches me any time\.\r?$/, body)
    steps = [ "What happens next",
      "1. Email me at #{address}. I can only text numbers that start with +1.",
      "2. Want to text me? Add a cell that starts with +1 under Settings, then You. Once you confirm it, I’ll text you hello.",
      "Save my number and address so you’ll know it’s me." ]
    assert_includes body.gsub("\r\n", "\n"), steps.join("\n") + "\n"
    assert_no_match(/Text me at|text you hello from|To text me any time|No hello text|To email me, write to/, body)
  ensure
    remove_email_settings
  end

  test "self-serve, her cell kept but not yet confirmed, the email is as before" do
    install_email_settings
    @agent.workspace.update!(self_serve: true)
    @agent.update_column(:phone_number, "4165550123")
    perform_enqueued_jobs { ApprovalPhone.ask(@user, MOBILE, agent: @agent) }
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent.reload).email }
    body = ActionMailer::Base.deliveries.sole.body.to_s

    assert body.start_with?("I’ve texted you a code."), body
    assert_includes body, "Text me at (416) 555-0123 or email #{@agent.email_address}, whichever is easier."
    assert_includes body, "1. I’ll text you hello from (416) 555-0123. Reply to get started."
    assert_includes body, "No hello text in a few minutes? Write to support@example.com."
    assert_no_match(/start with \+1|That reaches me any time/, body)
  ensure
    remove_email_settings
  end

  test "while the cell isn't confirmed and its code was texted, the email says so first, and links her setup page" do
    @agent.update_column(:phone_number, "4165550123")
    perform_enqueued_jobs { ApprovalPhone.ask(@user, MOBILE, agent: @agent) }
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }

    body = ActionMailer::Base.deliveries.sole.body.to_s
    assert_match(/\AI’ve texted you a code\. Type it on your setup page, and I’ll text you hello\. Don’t share it with anyone\.\r?\nYour setup page: http:\/\/\S+\/setup\r?\n/, body)
  end

  test "the email links her Gmail's Google sign-in, for the person's own address, and says how she asks for passwords" do
    connector = @user.personal_workspace.mcp_servers.create!(user: @user, name: "gmail", enabled: false,
      url: "https://gmailmcp.googleapis.com/mcp/v1", conversation: @agent.conversation,
      oauth_scope: "https://www.googleapis.com/auth/gmail.readonly", oauth_client: { "client_id" => "synthetic", "client_secret" => "synthetic" })
    with_setting(:access, :emails, [ @user.email ]) do
      perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }
      token = ActionMailer::Base.deliveries.sole.body.to_s[%r{^To read and send your Gmail, sign in with Google here: http://localhost/google_account_start#(\S+)$}, 1]
      attempt = GoogleAccountStart.find_by!(token_digest: GoogleAccountStart.preview_digest(token))
      assert_equal [ connector, true ], [ attempt.current_connector, attempt.matches?(@user.email) ]
    end
    assert_includes ActionMailer::Base.deliveries.sole.body.to_s, "When I need a password, I’ll text you a secure link to type it in. I never see it."
  end

  test "the hello's first text is one SMS at the longest names: past 15 characters it drops \"your new assistant\", then cuts the name" do
    @agent.update_column(:phone_number, "4165550123")
    @user.update_column(:name, "Maximiliana Robin")
    @agent.update_column(:name, "Robin" * 30)
    welcome = Agent::Welcome.new(@user, @agent)

    assert_operator welcome.texts.first.length, :<=, DurableAssistants::Voipms::SMS_LIMIT
    assert_match(/\AHi, I'm (Robin)+R?o?b?i?n?\. Save this number\.\z/, welcome.texts.first)
    assert_equal [ welcome.texts.first ], DurableAssistants::Voipms.parts(welcome.texts.first)
  end

  test "someone here before the welcome, or confirming for an agent someone else made, gets none" do
    @agent.update_column(:phone_number, "4165550123")
    @user.update_column(:welcomed_at, 1.day.ago)
    confirm_mobile
    assert_equal 1, sent.size, "the code alone"

    other = create_user(name: "Maya")
    ApprovalPhone.create!(user: other, agent: @agent, number: "6045550111", confirmed_at: Time.current)
    perform_enqueued_jobs { Agent::Welcome.new(other, @agent).deliver }
    assert_empty @forms.select { it["dst"] == "6045550111" }, "not their new assistant: someone else made it"
    assert_empty ActionMailer::Base.deliveries
    assert_nil other.reload.welcomed_at
  end

  test "with what to take first picked at sign-up, her second text offers to start there; each text GSM-7 and one SMS" do
    @agent.update!(intake: { "take_first" => [ "Chasing quotes", "Scheduling" ] })
    @agent.update_column(:phone_number, "4165550123")
    confirm_mobile

    assert_equal [ "Hi, I'm #{@agent.name}, your new assistant. Save this number.", "You said chasing quotes first. Want me to start there?" ], sent.drop(1)

    @agent.update!(name: "J" * SignUp::AGENT_NAME_LIMIT)
    [ nil, *SignUp::TAKE_FIRST ].each do |pick|
      @agent.update!(intake: { "take_first" => [ pick ].compact })
      texts = Agent::Welcome.new(@user, @agent).texts
      assert_equal "Hi, I'm #{"J" * 30}. Save this number.", texts.first
      assert_equal(pick ? "You said #{pick.downcase_first} first. Want me to start there?" : "What should I take off your plate first?", texts.last)
      texts.each do |text|
        assert_operator text.length, :<=, DurableAssistants::Voipms::SMS_LIMIT
        assert_match %r{\A[A-Za-z0-9 .,'?()!-]+\z}, text, "GSM-7: straight apostrophes, nothing outside the basic set"
      end
    end
  end

  test "the email goes from her own address, through her own mail server where she has one, as AgentMailer sends hers" do
    install_email_settings
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }
    here = ActionMailer::Base.deliveries.sole
    assert_equal [ [ @agent.email_address ], @agent.name ], [ here.from, here[:from].display_names.first ]
    assert_nil here.delivery_method.settings[:user_name], "the install's way"

    install_fake_passbolt(name: "Agent mailbox", uri: "smtp.mail.example.com")
    account = @agent.create_mail_account!(address: "desk@mail.example.com", display_name: "Travel desk", smtp_host: "smtp.mail.example.com", vault_entry: "Agent mailbox")
    @user.update_columns(welcome_emailed_at: nil)
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent.reload).email }
    own = ActionMailer::Base.deliveries.last
    assert_equal "Travel desk <desk@mail.example.com>", own[:from].to_s
    assert_equal account.delivery_options, own.delivery_method.settings.slice(*account.delivery_options.keys)
  ensure
    remove_fake_passbolt
    remove_email_settings
  end

  private
    def confirm_mobile
      perform_enqueued_jobs do
        ApprovalPhone.ask(@user, MOBILE, agent: @agent)
        phone = @user.reload.approval_phone
        assert phone.confirm(phone.code)
      end
    end

    def sent = texts_in(@forms.select { it["dst"] == MOBILE })
end
