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
  # The one text an owner who ticked the box gets, beside her code.
  # The offer and the pick are lines in the email only.
  SIGNED_UP = %(#{DurableAssistants.config(:app, :name)}: you'll get texts from your assistant at localhost. Msg frequency varies. ) +
    "Msg & data rates may apply. Reply HELP for help, STOP to opt out."
  OFFER_EMAIL = "Would you like a short brief each morning and a wrap each evening of what got done? Tell me which, or both.".freeze

  setup do
    install_voipms_settings
    @user = create_user(name: "Robin Lee", email: "robin@example.com")
    @agent = @user.agents.sole
    @forms = stub_voipms
    @previous_smtp = Rails.application.config.x.mail[:smtp_address]
    Rails.application.config.x.mail[:smtp_address] = "smtp.agents.example.test"
    ActionMailer::Base.deliveries.clear
  end

  teardown do
    Rails.application.config.x.mail[:smtp_address] = @previous_smtp
    remove_voipms_settings
  end

  test "confirming the mobile with the box ticked has the agent text one confirmation, once, and email the person" do
    @agent.update_column(:phone_number, "4165550123")
    confirm_mobile

    assert_equal [ SIGNED_UP ], sent.drop(1), "after the code, the one confirmation"
    assert_match %r{\A[A-Za-z0-9 .,:'&?()!-]+\z}, SIGNED_UP, "GSM-7, straight apostrophe"
    perform_enqueued_jobs
    assert_equal [ SIGNED_UP ], sent.drop(1), "nothing follows it"
    assert_equal [ [ "4165550123", MOBILE ] ], @forms.map { it.values_at("did", "dst") }.uniq

    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ @user.email ], mail.to
    assert_equal "I'm #{@agent.name}, your new assistant", mail.subject
    body = mail.body.to_s
    assert_includes body, "Hi Robin,"
    assert_match(/^Text me at \(416\) 555-0123( or email \S+, whichever is easier)?\.$/, body)
    assert_match %r{^First, connect your tools so I can get to work:\r?\nhttp://\S+/setup\r?$}, body
    assert_includes body, OFFER_EMAIL
    assert_no_match %r{/conversations/}, body
    assert_no_match(/account rep|STOP|unsubscribe/i, body)

    @user.approval_phone.update!(confirmed_at: nil)
    confirm_mobile
    @agent.take_ordered_number("4165550124")
    perform_enqueued_jobs
    assert_equal 1, sent.count(SIGNED_UP), "never twice"
    assert_equal 1, ActionMailer::Base.deliveries.size
  end

  # Texts beyond the code only where she ticked the box; the welcome still comes by email.
  test "confirmed without the texting box ticked, she gets the code and the email, and no hello by text" do
    @agent.update_column(:phone_number, "4165550123")
    code_text = confirm_mobile(text_consent: false)

    assert_equal [ code_text ], sent, "the code alone"
    assert_equal [ @user.email ], ActionMailer::Base.deliveries.sole.to
    assert_nil @user.reload.welcomed_at
  end

  test "an agent whose number comes after the mobile is confirmed says hi then" do
    confirm_mobile_before_number
    assert_empty sent, "no number yet: nothing texted, not even the code"
    assert_nil @user.reload.welcomed_at

    perform_enqueued_jobs { @agent.take_ordered_number("4165550123") }
    assert_equal [ SIGNED_UP ], sent, "the code went before; now the confirmation"
  end

  test "the account rep is named, and reached at the support address" do
    @agent.update_column(:phone_number, "4165550123")
    with_setting(:app, :account_rep_name, "Marco") { confirm_mobile }

    rep = ActionMailer::Base.deliveries.sole.body.to_s.lines.grep(/account rep/).join
    assert_equal "Marco, your account rep, will check in as needed. Reach Marco anytime at support@example.com.", rep.strip
  end

  test "the email says what happens next, with her real number and address, and asks for the code while the cell isn't confirmed" do
    install_email_settings # her address, so the steps that name it are checked
    @agent.update_column(:phone_number, "4165550123")
    confirm_mobile
    body = ActionMailer::Base.deliveries.sole.body.to_s
    name, address = @agent.name, @agent.email_address
    assert address.present?, "her own address"

    assert_includes body, "What happens next"
    # "Text me at" is said once, above, not again as a step.
    assert_no_match(/to get started/, body)
    assert_includes body, "1. To email me, write to #{address}."
    assert_no_match(/reply in that thread|text you hello/, body)
    assert_includes body, "Save my number and address so you’ll know it’s me."
    assert_includes body, "Texts not coming through? Write to support@example.com."
    assert_no_match(/\{|\}|\bagent\b|\u2014/i, body, "no placeholder, no \"agent\", no em dash")
    assert_no_match(/texted you a code|Enter the code|setup page/, body, "confirmed: no code line")
    assert_no_match(/sign in with Google/, body, "no Gmail of hers to sign in to: no link")

    @user.update_columns(welcome_emailed_at: nil)
    @user.approval_phone.update!(confirmed_at: nil)
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }
    held = ActionMailer::Base.deliveries.last.body.to_s
    assert_match(/\AHi Robin,\r?\n\r?\nMy phone number is being set up\. Once it’s ready, I’ll text you a code\./, held, "the greeting first, then the code")
  ensure
    remove_email_settings
  end

  # Held: no number was free, so the code goes only once /setup shows its box (ApprovalPhone#text_held_code).
  test "while the cell isn't confirmed and its code is held, the email says the code comes once her number is set up, and links her setup page" do
    install_email_settings
    ApprovalPhone.hold(@user, MOBILE, agent: @agent, text_consent: true)
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }

    body = ActionMailer::Base.deliveries.sole.body.to_s
    assert_match(/\AHi Robin,\r?\n\r?\nMy phone number is being set up\. Once it’s ready, I’ll text you a code\. Type it on your setup page to confirm your cell\. Don’t share it with anyone\.\r?\nYour setup page: http:\/\/\S+\/setup\r?\n/, body)
    assert_no_match(/texted you a code/, body, "no code has gone yet")
    assert (address = @agent.email_address), "her own address"
    assert_match(/^What happens next\r?\n1\. To email me, write to #{Regexp.escape(address)}\.\r?\n\r?\n/, body, "only the email step, numbered 1")
    assert_match(/^Email me at #{Regexp.escape(address)}\. Once my number is ready, you can text me too\.\r?$/, body)
    assert_no_match(/Text me at/, body, "no number to text yet")
    assert_no_match(/Text me at .* to get started|Save my number|Texts not coming through/, body, "no number yet: none of the phone's lines")
  ensure
    remove_email_settings
  end

  test "held, with no number and no address of her own, the email has no line saying how to reach her" do
    ApprovalPhone.hold(@user, MOBILE, agent: @agent, text_consent: true)
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }

    body = ActionMailer::Base.deliveries.sole.body.to_s
    assert_nil @agent.email_address
    assert_no_match(/Text me at|Email me at/, body)
    # The greeting, then the held code's paragraph, then straight to setting up: no line on how to reach her.
    assert_match(/\AHi Robin,\r?\n\r?\nMy phone number is being set up\. .*\r?\nYour setup page: \S+\r?\n\r?\nFirst, connect your tools so I can get to work:/, body)
  end

  # No cell kept (as a cell outside the US and Canada once was at sign-up): no code is held or texted, and her number may not have come yet.
  test "with no number yet and no code held, the email says to email her where she has an address, and nothing where she hasn't" do
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }
    body = ActionMailer::Base.deliveries.last.body.to_s
    assert_nil @agent.email_address
    assert_no_match(/Text me at|Email me at/, body)
    assert_match(/^Hi Robin,\r?\n\r?\nFirst, connect your tools so I can get to work:/, body)

    install_email_settings
    @user.update_columns(welcome_emailed_at: nil)
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent.reload).email }
    body = ActionMailer::Base.deliveries.last.body.to_s
    assert_match(/^Email me at #{Regexp.escape(@agent.email_address)}\.\r?$/, body)
    assert_no_match(/Text me at|Once my number is ready/, body)
  ensure
    remove_email_settings
  end

  # Signed up self-serve with no cell kept (as a cell outside +1 once was), so none is texted, though she has a number.
  test "self-serve, no cell kept and her number on, the email says to email her and how to add a +1 cell" do
    install_email_settings
    @agent.workspace.update!(self_serve: true)
    @user.update!(username: "robin")
    @agent.update_column(:phone_number, "4165550123")
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent.reload).email }
    body = ActionMailer::Base.deliveries.sole.body.to_s
    address = @agent.email_address

    assert_match(/^Email me at #{Regexp.escape(address)}\. That reaches me any time\.\r?$/, body)
    steps = [ "What happens next",
      "1. Email me at #{address}. I can text only US and Canadian cells.",
      "2. Want to text me? Add your US or Canadian cell under Settings, then You. Once you confirm it, text me at (416) 555-0123.",
      "Save my number and address so you’ll know it’s me." ]
    assert_includes body.gsub("\r\n", "\n"), steps.join("\n") + "\n"
    assert_no_match(/to get started|Texts not coming through|To email me, write to/, body)
  ensure
    remove_email_settings
  end

  test "self-serve, her cell kept but not yet confirmed, the email is as before" do
    install_email_settings
    @agent.workspace.update!(self_serve: true)
    @user.update!(username: "robin")
    @agent.update_column(:phone_number, "4165550123")
    perform_enqueued_jobs { ApprovalPhone.ask(@user, MOBILE, agent: @agent, text_consent: true) }
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent.reload).email }
    body = ActionMailer::Base.deliveries.sole.body.to_s

    assert_match(/\AHi Robin,\r?\n\r?\nI’ve texted you a code\./, body, "the greeting first, then the code")
    assert_includes body, "Text me at (416) 555-0123 or email #{@agent.email_address}, whichever is easier."
    assert_no_match(/to get started/, body, "said once, above")
    assert_includes body, "1. To email me, write to #{@agent.email_address}."
    assert_includes body, "Texts not coming through? Write to support@example.com."
    assert_no_match(/US or Canadian cell under|That reaches me any time/, body)
  ensure
    remove_email_settings
  end

  test "while the cell isn't confirmed and its code was texted, the email says so first, and links her setup page" do
    @agent.update_column(:phone_number, "4165550123")
    perform_enqueued_jobs { ApprovalPhone.ask(@user, MOBILE, agent: @agent, text_consent: true) }
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }

    body = ActionMailer::Base.deliveries.sole.body.to_s
    assert_match(/\AHi Robin,\r?\n\r?\nI’ve texted you a code\. Type it on your setup page to confirm your cell\. Don’t share it with anyone\.\r?\nYour setup page: http:\/\/\S+\/setup\r?\n/, body)
  end

  # The pick, and the ask without one, moved from the dropped texts into the email. The password line
  # before them is gone until there's a vault.
  test "the email asks to start with what she picked first, or what to take off her plate, before the brief line" do
    @agent.update!(intake: { "take_first" => [ "Chasing quotes" ] })
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }
    picked = ActionMailer::Base.deliveries.last.body.to_s.gsub("\r\n", "\n")
    assert_includes picked, "\n\nYou said chasing quotes first. Want me to start there? Just reply.\n\nWould you like a short brief"

    @user.update_columns(welcome_emailed_at: nil)
    @agent.update!(intake: {})
    perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }
    unpicked = ActionMailer::Base.deliveries.last.body.to_s.gsub("\r\n", "\n")
    assert_includes unpicked, "\n\nWhat should I take off your plate first? Just reply.\n\nWould you like a short brief"
    [ picked, unpicked ].each { refute_match(/password|secure link/i, it) }
  end

  # The longest app name and host together: still one GSM-7 SMS.
  test "the confirmation stays one SMS with the longest app name and host together" do
    text = format(Agent::Welcome::OPT_IN, app: "Example Shared", site: "example.io.test")
    assert_equal 160, text.length
    assert DurableAssistants::Voipms.sms?(text)
    assert_equal 144, format(Agent::Welcome::OPT_IN, app: "Acorn", site: "acn.test").length
  end

  # acn.test has no vault yet, so the email promises no texted password link.
  # Her setup page, not Google's own start, which refuses an account at any other address.
  test "with a Gmail connection waiting, the email's Google line goes to her setup page and starts no sign-in, and promises no password link" do
    @user.personal_workspace.mcp_servers.create!(user: @user, name: "gmail", enabled: false,
      url: "https://gmailmcp.googleapis.com/mcp/v1", conversation: @agent.conversation,
      oauth_scope: "https://www.googleapis.com/auth/gmail.modify", oauth_client: { "client_id" => "synthetic", "client_secret" => "synthetic" })
    with_setting(:access, :emails, [ @user.email ]) do
      perform_enqueued_jobs { assert Agent::Welcome.new(@user, @agent).email }
      assert_match %r{^To read and send your Gmail, sign in with Google here: http://\S+/setup\r?$}, ActionMailer::Base.deliveries.sole.body.to_s
      assert_equal 0, GoogleAccountStart.count
    end
    body = ActionMailer::Base.deliveries.sole.body.to_s
    refute_includes body, "When I need a password"
    refute_match(/text you a secure link|I never see it/, body)
  end

  # The approved words, in the install's name and at its address, from the agent's own number only.
  test "the confirmation is in the install's name and at its address, one SMS, and only from her own number" do
    @agent.update_column(:name, "J" * SignUp::AGENT_NAME_LIMIT)
    with_setting(:app, :name, "Acorn") do
      with_setting(:app, :url, "https://acn.test") do
        confirm_mobile_before_number
        assert_empty sent, "no number of its own: nothing goes from any other"
        perform_enqueued_jobs { @agent.take_ordered_number("4165550123") }
      end
    end
    words = "Acorn: you'll get texts from your assistant at acn.test. Msg frequency varies. " \
      "Msg & data rates may apply. Reply HELP for help, STOP to opt out."
    assert_equal [ words ], sent
    assert_equal [ "4165550123" ], @forms.select { it["message"] == words }.map { it["did"] }
    assert DurableAssistants::Voipms.sms?(words)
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

  # Ruling 3: the pick and the offer are no longer texts, for anyone; a job queued for them sends nothing.
  test "a job queued for the old second text or the offer sends nothing, ticked or not" do
    @agent.update!(intake: { "take_first" => [ "Chasing quotes" ] })
    @agent.update_column(:phone_number, "4165550123")
    confirm_mobile
    before = sent.size
    WelcomeJob.perform_now(@user.reload, @agent, second: true)
    WelcomeJob.perform_now(@user.reload, @agent, offer: true)
    assert_equal before, sent.size
    assert_empty sent.grep(/Want me to start there|take off your plate|brief each morning/)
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
    def confirm_mobile(text_consent: true)
      code_text = nil
      perform_enqueued_jobs do
        ApprovalPhone.ask(@user, MOBILE, agent: @agent, text_consent:)
        phone = @user.reload.approval_phone
        code_text = phone.code_text
        assert phone.confirm(phone.code)
      end
      code_text
    end

    # With no number yet, ApprovalPhone.ask mints no code and texts nothing; confirm the saved phone
    # directly so after_update_commit enqueues WelcomeJob before @agent receives its own number.
    def confirm_mobile_before_number(text_consent: true)
      perform_enqueued_jobs do
        assert ApprovalPhone.ask(@user, MOBILE, agent: @agent, text_consent:)
        phone = @user.reload.approval_phone
        assert_nil phone.code
        phone.update!(confirmed_at: Time.current)
      end
    end

    def sent = texts_in(@forms.select { it["dst"] == MOBILE })
end
