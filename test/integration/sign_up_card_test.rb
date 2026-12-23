require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# On an install with the sign-up card (APP__SIGN_UP_CARD), a new person lands
# on one card after sign-in instead of the username page: their name, their
# email, their cell, their street address and the two agreements, each required. Their username
# comes from their email, their cell starts the mobile's code and number
# (ApprovalPhone.give), and they go home, to her card: the welcome email carries the next step. Off, sign-up is as it was.
class SignUpCardTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  EMAIL = "Marco.Smith+x@example.com"
  EMERGENCY = "I understand Durable Assistants can’t call 911 or other emergency services."
  TERMS = "I choose the English version of the Terms. I agree to them and to the Privacy Policy, and I’m using Durable Assistants for work (a business, my job, or as a PA)."
  LINE = "Required. We’ll text you a code to confirm it’s yours. US and Canadian cells only for now."
  # The approved words for 10DLC, and the hint: optional and unticked.
  TEXTS = "Yes, Durable Assistants may text me: approval requests, account notices and messages from my assistant at localhost. " \
    "Message frequency varies. Message and data rates may apply. Reply STOP to opt out, HELP for help. " \
    "We don’t share cell numbers with third parties for marketing. Terms · Privacy"
  TEXTS_HINT = "Optional. Tick it and she’ll text you when she needs your yes, plus account notices. Reply STOP any time to end them. " \
    "Leave it unticked and we’ll only text you the code you ask for and answers to texts you send."
  # /setup's line for a person with no cell kept (setups/show).
  ABROAD = "She can text only US and Canadian cells. Until you add one, she works with you by email."

  setup do
    install_sidecar_settings
    install_voipms_settings
    @texts = stub_voipms
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "the card's agreements name the install, and its bigger-team line its support address" do
    card_on do
      with_setting(:app, :name, "Office Helper") do
        with_setting(:app, :support_address, "help@office.example") { sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example") }
      end

      assert_select "label", text: "I understand Office Helper can’t call 911 or other emergency services."
      assert_select "label", text: "I choose the English version of the Terms. I agree to them and to the Privacy Policy, and I’m using Office Helper for work (a business, my job, or as a PA)."
      assert_select "a[href='mailto:help@office.example']", "Talk to us."
    end
  end

  test "sign-in lands on the card: name, email and cell, the two agreements unticked, and the button" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_equal edit_sign_up_path, path
      assert_select "h1", "Shortest hiring process you’ll ever run."
      assert_select "form input:not([type=hidden]):not([type=checkbox]):not([type=submit])", count: 9
      # The name and email are the account's: shown, not asked again.
      assert_select "#sign_up_as", "Marco Example, marco.smith+x@example.com"
      assert_select "input[name='sign_up[name]'], input[name='sign_up[email]']", count: 0
      assert_select "label[for=sign_up_number]", "Your cell"
      assert_select "input[type=tel][name='sign_up[number]'][required]"
      assert_select "input[type=checkbox][required]", count: 2
      assert_select "input[type=checkbox][name='sign_up[texts]']:not([required])", count: 1
      assert_select "input[type=checkbox][checked]", count: 0
      assert_select "label", text: EMERGENCY
      assert_select "label", text: TERMS
      assert_select "input[type=submit][value='Continue']"
      assert_select "[required][name*=business], [required][name*=take_first], [required][name*=day_one]", count: 0
    end
  end

  test "the card asks first what to call her, with her name filled in, and says so in the first email she sends" do
    card_on do
      with_setting(:app, :starter_name, "Jane") do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

        assert_select "h1 + p", "No interviews. No references. No awkward “so where do you see yourself in five years.” Fill out one form and she texts you hello."
        assert_select "h1 + p + p", "For the position of: your new office assistant."
        assert_equal "sign_up_agent_name", css_select("form input:not([type=hidden])").first["id"]
        assert_select "label[for=sign_up_agent_name]", "What should we call her?"
        assert_select "input[name='sign_up[agent_name]'][value='Jane'][required]:not([placeholder])"
        assert_select "#sign_up_agent_name_hint", "Her first email to you: “I’m Jane, your new assistant”"
      end
    end
  end

  test "the name chosen is hers, and her address starts with it at the person's handle" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(agent_name: "Robin")

      assert_redirected_to setup_path
      starter = signed_in.starter
      assert_equal "Robin", starter.name
      assert_equal "robin.marcosmith", starter.email_name
    end
  end

  # The card's username was the email's alone, so a common name came out with a number. It is theirs to pick,
  # filled in and checked as the username page does, with that page's label and words.
  test "the card offers a username, filled in from their name, in the username page's words" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_select "label[for=sign_up_username]", "Your username"
      assert_select "input[name='sign_up[username]'][value='marcoexample'][required][maxlength='30']"
      assert_select "#sign_up_username_hint", "It’s your name on #{DurableAssistants.config(:app, :name)}, and how people find you when they invite you. Short and easy to spell works best."
    end
  end

  test "a username picked on the card is theirs, and her address starts with it at that handle" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(agent_name: "Robin", username: "fern")

      assert_redirected_to setup_path
      assert_equal "fern", signed_in.username
      assert_equal "robin.fern", signed_in.starter.email_name
    end
  end

  test "a username another has is refused on the card, and says so under it as the username page does" do
    User.create!(oidc_sub: "robin-old", email: "robin@example.com", username: "fern")
    refused card(username: "fern"), :username, "@fern is taken"
  end

  # Free when the card was checked, taken by another just before it was saved: the unique index refuses it
  # (RecordNotUnique), the other's row stays, and a username they picked comes back to the card taken rather than
  # being swapped for another.
  test "a username picked on the card and taken by another at the same moment comes back to the card taken" do
    taken = false
    racer = ->(user) do
      next if taken || user.username != "fern"
      taken = true
      User.current_transaction.after_rollback { User.create!(oidc_sub: "racer", email: "racer@example.com", username: "fern") }
      raise ActiveRecord::RecordNotUnique, "UNIQUE constraint failed: users.username"
    end
    User.set_callback(:update, :before, racer)
    refused card(username: "fern"), :username, "@fern is taken"
    assert taken
  ensure
    User.skip_callback(:update, :before, racer)
  end

  # Only the username's own clash comes back to the card: any other unique write in the sign-up that loses a race (her
  # address, taken by another agent at the same moment) goes again, as before, and her address takes the next free one.
  test "a username picked on the card that is free, with her address taken at the same moment, signs up with the next free address" do
    other = create_user(name: "Racer").agents.sole
    taken = false
    racer = ->(agent) do
      next if taken || !agent.will_save_change_to_email_name? || agent.id == other.id
      taken = true
      Agent.where(id: other.id).update_all(email_name: agent.email_name) # tenancy-ok: another agent takes her address first
    end
    Agent.set_callback(:update, :before, racer)
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(agent_name: "Robin", username: "fern")

      assert taken
      assert_redirected_to setup_path
      assert_equal "fern", signed_in.username
      assert_match(/\Arobin\d*\.fern\z/, signed_in.starter.email_name)
    end
  ensure
    Agent.skip_callback(:update, :before, racer)
  end

  test "a username that isn't one is refused on the card, and says so under it as the username page does" do
    refused card(username: "Fern!"), :username, "@fern! uses only letters, digits and inner hyphens, up to 30"
  end

  test "no name for her is refused, and says so under it" do
    refused card(agent_name: ""), :agent_name, "Give her a name, or keep Jane."
  end

  test "a name for her over 30 characters is refused, and says so under it" do
    refused card(agent_name: "R" * 31), :agent_name, "Keep it to 30 characters or less."
  end

  test "under the cell, its hint says it is required, why, and that only US and Canadian cells are texted, once; the old hints are gone" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_select "p#sign_up_reach.field__hint", LINE
      assert_equal 1, css_select("body").text.scan(LINE).size
      assert_select "input#sign_up_number[aria-describedby~=sign_up_reach]"
      # The cell's hint describes the cell only.
      assert_select "[aria-describedby~=sign_up_reach]", count: 1
      assert_select "#sign_up_abroad, [data-handle-target=abroad], [data-action*='handle#abroad']", count: 0
      assert_no_match(/Your assistant texts you here|You’ll work with your assistant by text|start with \+1/, response.body)
    end
  end

  test "the texting box is optional and unticked, in the approved words, with the Terms and Privacy linked and the hint under it" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_select "label.choice", text: TEXTS do
        assert_select "input#sign_up_texts[type=checkbox][name='sign_up[texts]']:not([required]):not([checked])"
        assert_select "a[href='/terms']", "Terms"
        assert_select "a[href='/privacy']", "Privacy"
      end
      assert_select "p#sign_up_texts_hint.field__hint", TEXTS_HINT
      assert_select "input#sign_up_texts[aria-describedby=sign_up_texts_hint]"
    end
  end

  # The box starts unticked for everyone; only her own tick, on the card just refused, is kept.
  test "a refused card keeps the texts box as she left it: ticked if she ticked it, else unticked" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      assert_select "#sign_up_texts:not([checked])", 1

      patch sign_up_path, params: card(number: "(604) 555", texts: "1")
      assert_response :unprocessable_entity
      assert_select "#sign_up_texts[checked]", 1
      assert_nil signed_in.approval_phone, "nothing is agreed until the card is taken"

      patch sign_up_path, params: card(number: "(604) 555")
      assert_response :unprocessable_entity
      assert_select "#sign_up_texts:not([checked])", 1

      get edit_sign_up_path
      assert_select "#sign_up_texts:not([checked])", 1
    end
  end

  test "ticked, her cell agrees to texts as she signs" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      freeze_time do
        patch sign_up_path, params: card(texts: "1")
        assert_redirected_to setup_path
        assert_equal Time.current, signed_in.approval_phone.texts_agreed_at
      end
    end
  end

  test "unticked, her cell is kept and agrees to nothing" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card
      assert_redirected_to setup_path
      assert_equal "6045550199", signed_in.approval_phone.number
      assert_nil signed_in.approval_phone.texts_agreed_at
    end
  end

  # The box ticked, her assistant texts her its cards (users.when_missed: text), as the
  # box's words say; unticked, she starts no text: no card, no hello. Her code and answers to her own texts still go (Agent#text).
  test "ticked, her assistant texts her its cards as she signs: a card asked once her cell is confirmed is texted" do
    card_on do
      person, starter, = signed_up_and_confirmed(texts: "1")
      assert person.reload.when_missed_text?, "her cards come by text"

      asked = card_asked(starter)
      assert ApprovalText.exists?(invocation: asked, user: person), "the card is offered by text"
      assert_includes performed_jobs.map { it["job_class"] }, "ApprovalTextJob"
      assert_includes texts_in(@texts), Agent::IncomingText.fill(Agent::Welcome::OPT_IN), "and her hello"
    end
  end

  test "unticked, her assistant starts no text: no card text and no hello, while her code still goes" do
    card_on do
      person, starter, code_text = signed_up_and_confirmed(texts: nil)
      assert person.reload.when_missed_email?, "her cards stay in the app and email"

      asked = card_asked(starter)
      assert asked.awaiting_person?
      assert_not ApprovalText.exists?(invocation: asked), "no card text"
      assert_not_includes (enqueued_jobs + performed_jobs).map { it["job_class"] }, "ApprovalTextJob"
      assert_not_includes texts_in(@texts), Agent::IncomingText.fill(Agent::Welcome::OPT_IN), "no hello"
      assert_includes texts_in(@texts), code_text, "the code she asked for still goes (Agent#text :code)"
    end
  end

  test "the card links the Terms and the Privacy Policy" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_select "a[href='/terms']", "Terms"
      assert_select "a[href='/privacy']", "Privacy Policy"
      assert_select "p.offer__terms-fr", "The Terms are also in French: Conditions en français."
      assert_select "p.offer__terms-fr a[href='/terms/fr'][lang='fr-CA']", "Conditions en français"
      assert_operator response.body.index("offer__terms-fr"), :<, response.body.index('type="submit" name="commit"'), "before the button"
    end
  end

  test "both ticked: the name, a username from the email and both times are saved, the number is ordered near the cell, and it goes home" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      person = signed_in
      starter = person.starter

      freeze_time do
        assert_enqueued_with(job: PhoneNumberOrderJob, args: [ starter, { country: "CA", region: "BC", area_code: "604" } ]) do
          patch sign_up_path, params: card(name: "Marco Q. Example", number: "(604) 555-0199")
        end
        assert_redirected_to setup_path

        person.reload
        assert_equal "Marco Example", person.name, "the account's name, shown and not asked again, whatever is sent"
        assert_equal "marcosmith", person.username
        assert_equal Time.current, person.emergency_notice_accepted_at
        assert_equal Time.current, person.terms_accepted_at
        assert_equal [ "2 January 2027", "en" ], [ person.terms_version, person.terms_locale ],
          "the English Terms, as dated on the page"
        assert_match(/\A\d{1,2} [A-Z][a-z]+ \d{4}\z/, person.terms_version)
        assert person.approval_phone.held?
        assert_equal "6045550199", person.approval_phone.number
      end
    end
  end

  # Her zone is the browser's, else the cell's, and her number's area code the cell's:
  # the card holds no street address.
  test "the card asks for no street address, and a card sent with one keeps none" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      assert_select "input[name='sign_up[address]'], label[for=sign_up_address], #sign_up_address_hint", count: 0
      assert_no_match(/street address/i, css_select("form").text)

      patch sign_up_path, params: card(address: "12 Main St, Toronto ON M5V 3L9")
      assert_redirected_to setup_path
      assert_nil User.connection.select_value(User.where(id: signed_in.id).select(:address).to_sql) # tenancy-ok: the test reads the person it signed in
    end
  end

  test "Settings, You asks for no street address" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example", ordinary: false)
      patch sign_up_path, params: card
      get settings_account_path

      assert_response :success
      assert_select "#user_address_form, input[name='user[address]'], #user_address_help", count: 0
    end
  end

  test "signing the card goes straight to /setup" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card

      assert_redirected_to setup_path
      follow_redirect!
      assert_select "h1", /\ASay hello to /
    end
  end

  test "a spare with the cell's area code is hers first, then one in the cell's province, before an older one elsewhere" do
    card_on do
      PhoneNumberOrder.create!(number: "6045550101", state: "spare")
      PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      PhoneNumberOrder.create!(number: "6475550102", state: "spare")
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(number: "(647) 555-0157")

      assert_equal "6475550102", signed_in.starter.reload.phone_number
    end
  end

  test "with none at the cell's area code, a spare in the cell's province is hers before an older one elsewhere" do
    card_on do
      PhoneNumberOrder.create!(number: "6045550101", state: "spare")
      PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(number: "(647) 555-0157")

      assert_equal "4165550100", signed_in.starter.reload.phone_number
    end
  end

  test "the zone the browser reports is her time zone, whatever the cell" do
    assert_equal "Eastern Time (US & Canada)", zone_after(card(number: "(604) 555-0199").merge(time_zone: "America/Toronto"))
  end

  test "a zone from the browser that isn't one leaves her the cell's: a 647 is Toronto, not Pacific" do
    assert_equal "Eastern Time (US & Canada)", zone_after(card(number: "(647) 555-0157").merge(time_zone: "Mars/Olympus"))
  end

  test "no zone from the browser, her time zone is the cell's: a 647 is Toronto, not Pacific" do
    assert_equal "Eastern Time (US & Canada)", zone_after(card(number: "(647) 555-0157"))
  end

  test "with a spare number bought ahead, signing up gives it to her at once and texts the code from it: nothing is bought, and the next spare is ordered" do
    card_on do
      spare = PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      starter = signed_in.starter

      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { patch sign_up_path, params: card(number: "(604) 555-0199") }
      assert_redirected_to setup_path

      assert_equal "4165550100", starter.reload.phone_number
      assert_equal [ starter.id, "ordered" ], spare.reload.slice(:agent_id, :state).values
      assert_not_includes @texts.map { it["method"] }, "orderDID", "nothing is bought in the request"
      assert_not signed_in.approval_phone.held?
      assert_equal [ [ "4165550100", "6045550199" ] ], @texts.select { it["method"] == "sendSMS" }.map { it.values_at("did", "dst") }.uniq
      assert_includes texts_in(@texts).sole, signed_in.approval_phone.code
      assert_enqueued_with(job: PhoneNumberOrderJob, args: [ nil, nil ])
    end
  end

  test "with no spare number, her number is ordered near the cell as before, that is logged, and a spare is ordered" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      starter = signed_in.starter

      log = capture_log { patch sign_up_path, params: card(number: "(604) 555-0199") }
      assert_redirected_to setup_path

      assert_nil starter.reload.phone_number
      assert signed_in.approval_phone.held?
      assert_enqueued_with(job: PhoneNumberOrderJob, args: [ starter, { country: "CA", region: "BC", area_code: "604" } ])
      assert_enqueued_with(job: PhoneNumberOrderJob, args: [ nil, nil ])
      assert_match(/Agent #{starter.id}: no spare number/, log)
    end
  end

  test "a username from the email already taken takes the next number" do
    card_on do
      User.create!(oidc_sub: "robin-old", email: "robin@example.com", username: "marcosmith")

      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card

      assert_equal "marcosmith2", signed_in.username
    end
  end

  test "a cell that isn't one says what to give, under the cell, and orders nothing" do
    refused card(number: "12345"), :number, "Use a 10-digit Canadian or US cell number."
  end

  test "no cell is refused, says so under the cell, and orders nothing" do
    refused card(number: ""), :number, "Enter your cell number."
  end

  # An account with a name is never asked again (the card shows it); one without is, and a blank one is refused.
  test "no name, where the account has none, is refused, and says so under the name" do
    refused card(name: ""), :name, "We need your name for the offer.", as: { email: EMAIL, name: "" }
  end

  test "no email is refused, says so under the email, and orders nothing" do
    refused card(email: ""), :email, "Enter your email."
  end

  test "an email that isn't one is refused, and says so under the email" do
    refused card(email: "marco@"), :email, "Check your email address."
  end

  test "an email another person's account has says to sign in instead, and orders nothing" do
    User.create!(oidc_sub: "robin-old", email: "robin@example.com", name: "Robin Example")

    refused card(name: "Robin Example", email: "robin@example.com"), :email, "That email already has an account. Sign in instead.",
      as: { email: "robin@example.com", name: "Robin Example" }
  end

  test "a cell another person has confirmed as their mobile is hers too: the card goes through and her code is on its way" do
    robin = User.create!(oidc_sub: "robin-old", email: "robin@example.com", name: "Robin Example")
    ApprovalPhone.create!(user: robin, agent: robin.start_agent("Robin's assistant"), number: "6045550199", confirmed_at: Time.current)

    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(number: "(604) 555-0199")

      assert_redirected_to setup_path
      assert_equal "6045550199", signed_in.approval_phone.number
      assert robin.approval_phone.reload.confirmed?, "hers stays confirmed"
    end
  end

  test "a cell that isn't one says so once, under the field and not inside its box, and keeps the number typed" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(number: "(604) 555")

      assert_response :unprocessable_entity
      assert_equal 1, response.body.scan("Use a 10-digit Canadian or US cell number.").size
      assert_select "input#sign_up_number[aria-invalid=true][autofocus] + #sign_up_number_error", "Use a 10-digit Canadian or US cell number."
      assert_select "input#sign_up_number[value='(604) 555']"
    end
  end

  test "either agreement left unticked is refused, says so under it: nothing saved, no number held or ordered" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      person = signed_in

      [ [ :terms, card(terms: "0") ], [ :terms, card.tap { it[:sign_up].delete(:terms) } ],
        [ :emergency_notice, card(emergency_notice: "0") ], [ :emergency_notice, card.tap { it[:sign_up].delete(:emergency_notice) } ] ].each do |unticked, params|
        assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { patch sign_up_path, params: params }
        assert_response :unprocessable_entity, "refused with #{params}"
        assert_select "#sign_up_#{unticked}_error", "Tick both boxes to continue."
        person.reload
        assert_nil person.approval_phone, "no mobile with #{params}"
        assert_nil person.emergency_notice_accepted_at
        assert_nil person.terms_accepted_at
        assert_nil person.username
      end
    end
  end

  test "signing up sends the welcome email at once, the cell not yet confirmed, and only once" do
    mailing do
      card_on do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
        person, starter = signed_in, signed_in.starter

        perform_enqueued_jobs(only: MailDeliveryJob) { patch sign_up_path, params: card }
        assert person.reload.approval_phone.held?
        mail = ActionMailer::Base.deliveries.sole
        assert_equal [ person.email ], mail.to
        assert_equal "I'm #{starter.name}, your new assistant", mail.subject

        get "/setup"
        assert_no_match ABROAD, response.body

        # The agent's number comes, the cell is confirmed: no hello text until PR 5 adds the card's texting box, and the email not again.
        perform_enqueued_jobs(except: PhoneNumberOrderJob) do
          starter.take_ordered_number("4165550123")
          get "/setup"
          phone = person.reload.approval_phone
          assert phone.confirm(phone.code)
        end
        assert_equal 0, texts_in(@texts).count { it.include?("you'll get texts from your assistant") }
        assert_equal 1, ActionMailer::Base.deliveries.size
      end
    end
  end

  test "a cell outside the US and Canada, +1 or another country's, is refused, says why under the cell, and nothing is saved, sent or ordered" do
    refusal = "We can text only US and Canadian cells for now. To ask about yours, write to help@office.example."
    mailing do
      card_on do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
        person = signed_in

        # +65 9234 5678 is ten digits in Alabama's 659 once its +65 is gone; Jamaica's 876 is +1.
        [ "+1 876 555 0100", "(876) 555-0100", "+65 9234 5678", "+65 9123 4567", "+44 20 7946 0958" ].each do |number|
          with_setting(:app, :support_address, "help@office.example") do
            assert_no_enqueued_jobs(only: PhoneNumberOrderJob) do
              perform_enqueued_jobs(except: PhoneNumberOrderJob) { patch sign_up_path, params: card(number: number) }
            end
          end
          assert_response :unprocessable_entity, number
          assert_select "input#sign_up_number + #sign_up_number_error", refusal
          assert_equal 1, response.body.scan("We can text only US and Canadian cells").size, number
          assert_select "input#sign_up_number[value=?]", number
          person.reload
          assert_nil person.username, number
          assert_nil person.terms_accepted_at, number
          assert_nil person.approval_phone, number
        end
        assert_empty texts_in(@texts)
        assert_empty ActionMailer::Base.deliveries
      end
    end
  end

  [ [ "Toronto", "(416) 555-0100" ], [ "San Francisco", "+1 415 555 0100" ], [ "Washington", "202-555-0100" ],
    [ "Puerto Rico", "+1 (787) 555-0100" ], [ "the US Virgin Islands", "340 555 0100" ] ].each do |place, number|
    test "a cell in #{place} signs up, and its code is on its way" do
      card_on do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
        patch sign_up_path, params: card(number: number)

        assert_redirected_to setup_path
        assert_equal "marcosmith", signed_in.username
        assert_equal number.delete("^0-9").delete_prefix("1"), signed_in.approval_phone.number
        assert signed_in.approval_phone.held?
      end
    end
  end

  test "with the card off, sign-up is the username page, as before" do
    ordering_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_equal edit_username_path, path
      assert_select "h1", "Pick your handle."
    end
  end

  test "the card texts no code: /setup waits for her number, the code is texted from it once it lands, and /setup shows the box" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      person, starter = signed_in, signed_in.starter
      perform_enqueued_jobs(except: PhoneNumberOrderJob) { patch sign_up_path, params: card }
      assert_redirected_to setup_path
      assert_empty texts_in(@texts), "nothing texted before a screen asks"

      get "/setup"
      assert_select "title", /\ASay hello to /
      assert_select "h1", /\ASay hello to /
      assert_select "p", "#{starter.name} is getting her phone number. When it’s ready, she’ll text a code to (604) 555-0199. You don’t need to wait here."
      assert_select "meta[http-equiv=refresh]", count: 0
      assert_empty texts_in(@texts)

      perform_enqueued_jobs(except: PhoneNumberOrderJob) { starter.take_ordered_number("4165550123") }
      assert_equal [ person.reload.approval_phone.code_text ], texts_in(@texts), "the number landing texts the code from it"

      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { get "/setup" }
      code = person.reload.approval_phone.code
      assert_equal [ person.approval_phone.code_text ], texts_in(@texts)
      assert_select "h1", "#{starter.name} just texted you a code."
      assert_select "p", "It went to (604) 555-0199. Type it below."
      assert_select "label", "Code"
      assert_select "input[name='approval_phone[code]'][inputmode=numeric][autocomplete=one-time-code][autofocus]"
      assert_select "input[type=submit][value='Confirm my cell']"
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { get "/setup" }
      assert_equal 1, texts_in(@texts).size, "showing the box again texts nothing more"

      perform_enqueued_jobs(except: PhoneNumberOrderJob) do
        patch settings_approval_phone_path, params: { approval_phone: { code: code }, setup: 1 }
      end
      assert_redirected_to "/setup"
      assert_nil flash[:notice], "/setup says its next step on the page; only the mobile's code takes Settings' notice on"
      assert person.approval_phone.reload.confirmed?
      assert_equal 0, texts_in(@texts).count { it.include?("you'll get texts from your assistant") }, "no hello without texting consent"
      follow_redirect!
      assert_select "h1", /\ASay hello to /
    end
  end

  # Never while her code is still to be typed, skipped for now or
  # waiting on her number.
  ALL_SET = "You’re all set. Next, connect your tools or start chatting."

  test "she is told she is all set once her code is typed, and not before: not on the code screen, nor when she skips it" do
    card_on do
      PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { patch sign_up_path, params: card }
      follow_redirect!
      assert_select "input[name='approval_phone[code]']"
      assert_select "#flash .flash", count: 0
      get setup_path(skip_code: 1)
      assert_select "#setup_all_set", count: 0

      patch settings_approval_phone_path, params: { approval_phone: { code: signed_in.approval_phone.code }, setup: 1 }
      follow_redirect!
      assert_select "#setup_all_set", ALL_SET
    end
  end

  test "while her assistant's number, and so her code, is still to come, nothing says she is all set" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card
      follow_redirect!
      assert_includes response.body, "is getting her phone number"
      assert_select "#setup_all_set", count: 0
    end
  end

  test "the code box is titled with her name, and its resend link reads as written" do
    card_on do
      PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      starter = signed_in.starter
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { patch sign_up_path, params: card(agent_name: "Robin") }
      get "/setup"

      assert_select "title", /\ARobin just texted you a code\./
      assert_select "h1", "Robin just texted you a code."
      assert_select "p", "It went to (604) 555-0199. Type it below."
      assert_select "input[type=submit][value='Confirm my cell']"
      assert_select "button", "Didn’t get it? Send a new code"
      assert_equal "Robin", starter.reload.name
    end
  end

  test "home says one step is left, with a link to the code box, while the code is texted and the cell unconfirmed" do
    card_on do
      PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      person = signed_in
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { patch sign_up_path, params: card(agent_name: "Robin") }

      get root_path
      assert_select ".home__step p", "One step left: type the code Robin texted to (604) 555-0199."
      assert_select ".home__step a[href=?]", setup_path, text: "Enter the code"

      perform_enqueued_jobs(except: PhoneNumberOrderJob) do
        patch settings_approval_phone_path, params: { approval_phone: { code: person.reload.approval_phone.code }, setup: 1 }
      end
      get root_path
      assert_select ".home__step", count: 0
    end
  end

  # Held: no number was free, so no code has gone yet (ApprovalPhone#held?), and home claims none: in the approved words, it comes
  # once her number does, and until then her address, only once her mailbox is there.
  test "while she has no number, home says she's getting one and will text the code, with her address once her mailbox is there" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(agent_name: "Robin")
      assert signed_in.approval_phone.held?
      get root_path

      assert_select ".home-card h2", "Robin"
      assert_select ".home__step p", "Robin is getting her phone number. When it’s ready, she’ll text (604) 555-0199 a code. Type it in here to finish."
      assert_select ".home__step a", count: 0
      assert_select ".home__step p", text: /Until then/, count: 0

      install_email_settings # her address is at the install's agents' domain
      signed_in.agents.sole.update_column(:mailbox_created_at, Time.current)
      get root_path
      assert_select ".home__step p", text: /\AUntil then, email her at \S+@\S+\.\z/
      assert_select ".home__step a[href^='mailto:']"
    ensure
      remove_email_settings
    end
  end

  # Her number came by a way that never texted her held code: home offers to send it, as /setup does.
  test "her number in but her code never sent, home's step sends it" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(agent_name: "Robin")
      person = signed_in
      person.agents.sole.update_column(:phone_number, "4165550100")
      assert person.approval_phone.reload.held?

      get root_path
      assert_select ".home__step p", "One step left: type the code Robin texted to (604) 555-0199."
      assert_select ".home__step form[action=?] input[type=hidden][name=?][value=?]", settings_approval_phone_path, "approval_phone[number]", "6045550199"

      post settings_approval_phone_path, params: { approval_phone: { number: "6045550199" }, setup: 1 }
      assert_not person.approval_phone.reload.held?, "the code went"
      get root_path
      assert_select ".home__step form[action=?]", settings_approval_phone_path, count: 0
    end
  end

  # Both answer her own action, so neither waits.
  test "signed up on her own at 22:00 in her zone, the code text and the hello after it go at once" do
    card_on do
      PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      travel_to Time.find_zone("America/Toronto").local(2026, 11, 16, 22, 0) do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example", ordinary: false)
        person, starter = signed_in, signed_in.starter
        perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { patch sign_up_path, params: card.merge(time_zone: "America/Toronto") }
        assert_equal [ person.approval_phone.reload.code_text ], texts_in(@texts), "the code at once"

        get "/setup"
        assert_select "h1", "#{starter.name} just texted you a code."
        perform_enqueued_jobs(except: PhoneNumberOrderJob, at: 1.minute.from_now) do
          patch settings_approval_phone_path, params: { approval_phone: { code: person.approval_phone.code }, setup: 1 }
        end
        assert person.approval_phone.reload.confirmed?
        # Until the card offers the texting box (PR 5), SignUp gives no texting consent, so only the code goes.
        assert_empty texts_in(@texts).drop(1), "only the code without texting consent"
      end
    end
  end

  test "her number landing with no one on /setup texts the code from it; opening /setup then texts no second" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      person, starter = signed_in, signed_in.starter
      perform_enqueued_jobs(except: PhoneNumberOrderJob) do
        patch sign_up_path, params: card
        starter.take_ordered_number("4165550123")
      end
      assert_not person.reload.approval_phone.held?
      assert_equal [ [ "4165550123", "6045550199" ] ], @texts.select { it["method"] == "sendSMS" }.map { it.values_at("did", "dst") }
      assert_equal [ person.approval_phone.code_text ], texts_in(@texts)

      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { get "/setup" }
      assert_select "h1", "#{starter.name} just texted you a code."
      assert_equal [ person.approval_phone.reload.code_text ], texts_in(@texts), "no second code"
    end
  end

  test "on /setup, a wrong code says so, and a new code can be sent" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      starter = signed_in.starter
      perform_enqueued_jobs(except: PhoneNumberOrderJob) do
        patch sign_up_path, params: card
        starter.take_ordered_number("4165550123")
        get "/setup"
      end

      patch settings_approval_phone_path, params: { approval_phone: { code: "000000" }, setup: 1 }
      assert_redirected_to "/setup"
      follow_redirect!
      assert_select "#approval_phone_code_error", "That code doesn’t match. Check the text and try again."

      perform_enqueued_jobs(only: ApprovalPhoneCodeJob) do
        post settings_approval_phone_path, params: { approval_phone: { number: "6045550199" }, setup: 1 }
      end
      assert_redirected_to "/setup"
      follow_redirect!
      assert_select "p", "Sent. Check your texts."
      assert_equal 2, texts_in(@texts).size
    end
  end

  test "what she should know goes on her: the business, its kind, what to take first and day one, in her intake and her brief" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(business_name: "Marco Renovations", business_kind: "Trades and construction",
        take_first: [ "", "Scheduling", "Chasing quotes", "Not one of ours" ], day_one: "Deposits are 50%. Never book on a Friday.")

      assert_redirected_to setup_path
      starter = signed_in.starter
      assert_equal({ "business_name" => "Marco Renovations", "business_kind" => "Trades and construction",
        "take_first" => [ "Chasing quotes", "Scheduling" ], "day_one" => "Deposits are 50%. Never book on a Friday." }, starter.intake)
      [ "Marco Renovations", "Trades and construction", "Chasing quotes, Scheduling", "Deposits are 50%. Never book on a Friday." ].each do |said|
        assert_includes starter.instructions, said
      end
    end
  end

  test "the business, its kind, what to take first and day one may all be left blank, and she signs up as before" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      instructions = signed_in.starter.instructions
      patch sign_up_path, params: card(business_name: "", business_kind: "", take_first: [ "" ], day_one: " ")

      assert_redirected_to setup_path
      starter = signed_in.starter
      assert_equal({}, starter.intake.to_h)
      assert_equal instructions, starter.instructions
      assert_equal "marcosmith", signed_in.username
    end
  end

  test "the card reads as written: each label in order, the picks, and no em dash or \"agent\"" do
    card_on do
      with_setting(:app, :starter_name, "Jane") do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

        assert_select "p", { text: /STEP 2 OF 2/i, count: 0 }
        labels = css_select("form .field > label:not(.choice), form legend, form summary").map { it.text.squish }
        assert_equal [ "What should we call her?", "Your cell", "Tell her about your business (optional)", "Business name", "What kind of business?",
          "What should she take off your plate first? (pick any)", "Anything she should know on day one?",
          "Your username @marcoexample", "Your username" ], labels
        assert_select "input[name='sign_up[business_name]'][placeholder='Marco Renovations']"
        assert_equal SignUp::KINDS, css_select("input[type=radio][name='sign_up[business_kind]']").map { it["value"] }
        assert_equal SignUp::TAKE_FIRST, css_select("input[type=checkbox][name='sign_up[take_first][]']").map { it["value"] }
        assert_select "textarea[name='sign_up[day_one]'][placeholder='Deposits are 50%. Never book on a Friday. Mrs. H likes a call.']"
        assert_select "p", "She asks before doing anything new. You can take any job back, any time. No card to start."
        assert_select "a[href='mailto:support@example.com']", "Talk to us."

        words = css_select(".offer").text
        assert_no_match(/\u2014/, words)
        assert_no_match(/\bagents?\b|\bAI\b|claude|gpt|gemini/i, words)
      end
    end
  end

  test "once the cell is confirmed, the offer page shows the one text she gets, ticked; unticked, none" do
    { "1" => [ Agent::IncomingText.fill(Agent::Welcome::OPT_IN) ], nil => [] }.each_with_index do |(texts, bubbles), n|
      card_on do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
        person, starter = signed_in, signed_in.starter
        perform_enqueued_jobs(except: PhoneNumberOrderJob) do
          patch sign_up_path, params: card(take_first: [ "Scheduling" ], texts: texts)
          starter.take_ordered_number("41655501#{23 + n}")
          get "/setup"
          patch settings_approval_phone_path, params: { approval_phone: { code: person.reload.approval_phone.code }, setup: 1 }
        end
        follow_redirect!

        assert_equal bubbles, css_select(".setup__bubble").map { it.text.squish }, "texts: #{texts.inspect}"
        assert_equal (bubbles.any? ? [ "#{starter.name} also texted you this:" ] : []),
          css_select(".setup__texts-label").map { it.text.squish }, "the line above them, ticked only"
        assert_select "title", /\ASay hello to /
        assert_select "h1", /\ASay hello to /
      end
      User.find_by!(oidc_sub: "77").destroy! # tenancy-ok: the test's own person, signed up again unticked
    end
  end

  # The card is paper whatever the system says, and each tick box is a tap target with its words.
  test "the card is light only, and each tick box sits inside its words" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_select "meta[name=theme-color]", 1
      assert_select "meta[name=theme-color][content=?]", "#faf6ee"
      assert_select "meta[name=color-scheme][content=light]", 1
      { emergency_notice: EMERGENCY, terms: TERMS }.each do |box, words|
        assert_select "label[for=sign_up_#{box}]", text: words do
          assert_select "input[type=checkbox][id=sign_up_#{box}][required]"
        end
      end
    end
  end

  # Numbers by hand: with ordering off and no spare, a person who signs the
  # card waits on one an admin gives from the console
  # (Agent#take_number_by_hand). The install's alert list hears of it once.
  test "with ordering off and no spare, signing the card tells the alert list once that her agent needs a number by hand" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new # the test's own is a null store, which keeps nothing
    with_setting(:app, :sign_up_card, true) do
      with_setting(:alerts, :emails, %w[ ops@example.test ]) do
        mailing do
          sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
          starter = signed_in.starter
          assert_error_reported(Agent::PhonePool::NumberNeeded) do
            perform_enqueued_jobs { patch sign_up_path, params: card }
          end

          alert = ActionMailer::Base.deliveries.select { it.to == [ "ops@example.test" ] }.sole
          assert_equal "Agent #{starter.id} needs a number assigned by hand", alert.subject
          assert_match "Agent.find(#{starter.id}).take_number_by_hand(", alert.text_part&.decoded || alert.body.to_s

          perform_enqueued_jobs do
            3.times { get "/setup" }
            PhoneNumberSweepJob.perform_now
            assert_not starter.reload.take_spare_number
          end
          assert_equal 1, ActionMailer::Base.deliveries.count { it.to == [ "ops@example.test" ] }, "once, not each reload, sweep or try"
        end
      end
    end
  ensure
    Rails.cache = cache
  end

  test "a US number given by hand turns its texts on at the install's callback, and texts her held code from it" do
    with_setting(:app, :sign_up_card, true) do
      with_setting(:voipms, :sms_token, "t" * 32) do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
        person, starter = signed_in, signed_in.starter
        perform_enqueued_jobs { patch sign_up_path, params: card }
        @texts.clear

        perform_enqueued_jobs(except: PhoneNumberOrderJob) { assert starter.take_number_by_hand("6505550142") }

        assert_equal "6505550142", starter.reload.phone_number
        enabled = @texts.select { it["method"] == "setSMS" }.sole
        assert_equal [ "6505550142", "1", PhoneNumberOrder.sms_callback ], enabled.values_at("did", "url_callback_enable", "url_callback")
        assert_equal [ [ "6505550142", "6045550199" ] ], @texts.select { it["method"] == "sendSMS" }.map { it.values_at("did", "dst") }
        assert_equal [ person.reload.approval_phone.code_text ], texts_in(@texts)
      end
    end
  end

  test "a number by hand that is not ten digits is refused loudly, and nothing is set or turned on" do
    starter = create_user(name: "Marco Example", email: EMAIL).agents.sole
    starter.workspace.update!(self_serve: true)

    [ "+16505550142", "650555014", "16505550142", "1505550142", "" ].each do |number|
      error = assert_raises(ArgumentError, number) { starter.take_number_by_hand(number) }
      assert_match "ten digits", error.message
    end
    assert_nil starter.reload.phone_number
    assert_empty @texts.select { it["method"] == "setSMS" }
  end

  test "a number by hand that is also a spare is taken from the pool, so no later sign-up is given it" do
    with_setting(:voipms, :sms_token, "t" * 32) do
      spare = PhoneNumberOrder.create!(number: "6505550142", state: "spare")
      starter = create_user(name: "Marco Example", email: EMAIL).agents.sole
      starter.workspace.update!(self_serve: true)

      starter.take_number_by_hand("6505550142")

      assert_not spare.reload.spare?
      later = create_user(name: "Robin Example", email: "robin@example.com").agents.sole
      assert_nil PhoneNumberOrder.take_spare(later), "never handed out again"
    end
  end

  test "a number by hand another agent has already is refused loudly, before its texts or the pool are touched" do
    with_setting(:voipms, :sms_token, "t" * 32) do
      create_user(name: "Robin Example", email: "robin@example.com").agents.sole.update_column(:phone_number, "6505550142")
      spare = PhoneNumberOrder.create!(number: "6505550142", state: "spare")
      starter = create_user(name: "Marco Example", email: EMAIL).agents.sole

      error = assert_raises(ArgumentError) { starter.take_number_by_hand("6505550142") }
      assert_match "another agent", error.message
      assert_nil starter.reload.phone_number
      assert_empty @texts.select { it["method"] == "setSMS" }, "the other agent's live number keeps its callback"
      assert spare.reload.spare?
    end
  end

  private
    def card(**fields)
      { sign_up: { name: "Marco Example", email: EMAIL.downcase, number: "6045550199", emergency_notice: "1", terms: "1" }.merge(fields) }
    end

    def capture_log
      output = StringIO.new
      previous = Rails.logger
      Rails.logger = ActiveSupport::BroadcastLogger.new(previous, ActiveSupport::Logger.new(output))
      yield
      output.string
    ensure
      Rails.logger = previous
    end

    def signed_in = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in

    # Signed up with the box as `texts` and a spare number (so her code goes at once), then her cell confirmed by its
    # code. The person, her starter and the code's text, read before confirming clears the code.
    def signed_up_and_confirmed(texts:)
      PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example", ordinary: false)
      person, starter, code_text = signed_in, signed_in.starter, nil
      perform_enqueued_jobs(except: PhoneNumberOrderJob) do
        patch sign_up_path, params: card(texts: texts)
        code_text = person.reload.approval_phone.code_text
        patch settings_approval_phone_path, params: { approval_phone: { code: person.approval_phone.code }, setup: 1 }
      end
      assert person.approval_phone.reload.confirmed?
      [ person, starter, code_text ]
    end

    # Her assistant asks her yes on a small card: a text it would send (ApprovalText.offered?: an approval, small).
    def card_asked(starter)
      starter.update!(asks_every_text: true)
      conversation = create_conversation(starter)
      arguments = { "to" => "4165550199", "body" => "Your parcel is here." }
      payload = invocation_payload(conversation, tool: "send_text", arguments: arguments, call_id: "send_1")
      perform_enqueued_jobs(only: ApprovalTextJob) do
        Invocation.receive(conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "send_text", arguments: arguments,
          digest: payload[:digest])
      end
      conversation.invocations.find_by!(call_id: payload[:callId])
    end

    # The starter's time zone once the card is sent with `params`.
    def zone_after(params)
      card_on do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
        patch sign_up_path, params: params
        assert_redirected_to setup_path
        signed_in.starter.reload.time_zone
      end
    end

    # The card sent with `params` is refused, the message under `field`, and nothing saved, held or ordered.
    def refused(params, field, message, as: { email: EMAIL, name: "Marco Example" })
      card_on do
        sign_in_via_ajent(subject: "77", **as)

        assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { patch sign_up_path, params: params }
        assert_response :unprocessable_entity
        assert_select "#sign_up_#{field}_error", message
        person = signed_in
        assert_nil person.approval_phone
        assert_nil person.username
        assert_nil person.terms_accepted_at
      end
    end

    def mailing(&block)
      ActionMailer::Base.deliveries.clear
      with_setting(:mail, :smtp_address, "smtp.example.com", &block)
    end

    # The card with the made-up install's Terms (test/fixtures/files/legal), which the card dates its agreement by.
    def card_on(&block)
      with_setting(:app, :legal_dir, "test/fixtures/files/legal") { with_setting(:app, :sign_up_card, true) { ordering_on(&block) } }
    end

    def ordering_on(&block)
      with_setting(:voipms, :order, true) do
        with_setting(:voipms, :order_cap, 5) do
          with_setting(:voipms, :order_routing, "account:100001_agents") do
            with_setting(:voipms, :order_pop, "16", &block)
          end
        end
      end
    end
end
