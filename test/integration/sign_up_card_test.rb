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
  TERMS = "I agree to the Terms and the Privacy Policy, and I’m using Durable Assistants for my business."
  LINE = "You’ll work with your assistant by text from this cell and by email from this address."
  ABROAD = "She can only text numbers that start with +1. Anywhere else, she works with you by email."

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
      assert_select "label", text: "I agree to the Terms and the Privacy Policy, and I’m using Office Helper for my business."
      assert_select "a[href='mailto:help@office.example']", "Talk to us."
    end
  end

  test "sign-in lands on the card: name, email and cell, the two agreements unticked, and the button" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_equal edit_sign_up_path, path
      assert_select "h1", "Shortest hiring process you’ll ever run."
      assert_select "form input:not([type=hidden]):not([type=checkbox]):not([type=submit])", count: 10
      # The name and email are the account's: shown, not asked again.
      assert_select "#sign_up_name.handle__given", "Marco Example"
      assert_select "#sign_up_email.handle__given", "marco.smith+x@example.com"
      assert_select "input[name='sign_up[name]'], input[name='sign_up[email]']", count: 0
      assert_select "label[for=sign_up_number]", "Your cell (#{signed_in.starter.name} texts here)"
      assert_select "input[type=tel][name='sign_up[number]'][required]"
      assert_select "input[type=checkbox][required]", count: 2
      assert_select "input[type=checkbox][checked]", count: 0
      assert_select "label", text: EMERGENCY
      assert_select "label", text: TERMS
      assert_select "input[type=submit][value='Sign the offer']"
      assert_select "[required][name*=business], [required][name*=take_first], [required][name*=day_one]", count: 0
    end
  end

  test "the card asks first what to call her, with her name filled in, and says what it is for" do
    card_on do
      with_setting(:app, :starter_name, "Jane") do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

        assert_select "p", "No interviews. No references. No awkward “so where do you see yourself in five years.” Fill out one form and she texts you hello."
        assert_equal "sign_up_agent_name", css_select("form input:not([type=hidden])").first["id"]
        assert_select "label[for=sign_up_agent_name]", "What should we call her?"
        assert_select "input[name='sign_up[agent_name]'][value='Jane'][required]:not([placeholder])"
        assert_select "#sign_up_agent_name_hint", "Jane, or any name you like. It’s also how her email address starts."
      end
    end
  end

  test "the name chosen is hers, and her address starts with it at the person's handle" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(agent_name: "Robin")

      assert_redirected_to root_path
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

      assert_redirected_to root_path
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
      assert_redirected_to root_path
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

  test "the line about text and email shows once, and the old hint is gone" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_equal 1, css_select("body").text.scan(LINE).size
      assert_no_match(/Your assistant texts you here/, response.body)
    end
  end

  test "the card links the Terms and the Privacy Policy" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_select "a[href='/terms']", "Terms"
      assert_select "a[href='/privacy']", "Privacy Policy"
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
        assert_redirected_to root_path

        person.reload
        assert_equal "Marco Example", person.name, "the account's name, shown and not asked again, whatever is sent"
        assert_equal "marcosmith", person.username
        assert_equal Time.current, person.emergency_notice_accepted_at
        assert_equal Time.current, person.terms_accepted_at
        assert person.approval_phone.held?
        assert_equal "6045550199", person.approval_phone.number
      end
    end
  end

  test "the card asks for their street address after the cell, required, and says what it sets" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

      assert_select "label[for=sign_up_address]", "Your street address"
      assert_select "input[type=text][name='sign_up[address]'][required][autocomplete='street-address'][aria-describedby=sign_up_address_hint]"
      assert_select "#sign_up_address_hint", "She keeps your hours."
      ids = css_select("form input:not([type=hidden]):not([type=checkbox]):not([type=radio]):not([type=submit])").map { it["id"] }
      assert_equal ids.index("sign_up_number") + 1, ids.index("sign_up_address")
    end
  end

  test "no street address is refused, and says so under it" do
    refused card(address: " "), :address, "Enter your street address."
  end

  test "the street address is kept on the person, as typed" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(address: "  8 Ave SW,  Calgary AB T2P 1J9 ")

      assert_equal "8 Ave SW, Calgary AB T2P 1J9", signed_in.address
    end
  end

  # Settings, You shows the street address typed on the card, in a field that changes it (settings/accounts/show).
  test "the street address signed up with shows on Settings, You, in its field, and a new one typed there shows instead" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example", ordinary: false)
      assert signed_in.starter.workspace.self_serve?
      patch sign_up_path, params: card(address: "12 Main St, Toronto ON M5V 3L9")
      assert_redirected_to root_path

      get settings_account_path
      assert_response :success
      assert_select "#user_address_form input[name='user[address]'][value=?]", "12 Main St, Toronto ON M5V 3L9"

      patch settings_account_path, params: { user: { address: "100 Granville St, Vancouver BC V6C 1T2" } }
      assert_redirected_to settings_account_path
      follow_redirect!
      assert_select "#user_address_form input[name='user[address]'][value=?]", "100 Granville St, Vancouver BC V6C 1T2"
      assert_equal "100 Granville St, Vancouver BC V6C 1T2", signed_in.address
    end
  end

  # A card sent back for its cell keeps the street address typed on it, and the card sent again saves it.
  test "a cell that isn't one sends the card back with the address still in its field; fixed and sent again, the address is saved and on Settings, You" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example", ordinary: false)
      patch sign_up_path, params: card(number: "(604) 555", address: "12 Main St, Toronto ON M5V 3L9")
      assert_response :unprocessable_content
      assert_select "#sign_up_number_error", "Use a 10-digit Canadian or US cell number."
      kept = css_select("input[name='sign_up[address]']").sole["value"]
      assert_equal "12 Main St, Toronto ON M5V 3L9", kept

      patch sign_up_path, params: card(number: "(604) 555-0142", address: kept)
      assert_redirected_to root_path
      assert_equal "12 Main St, Toronto ON M5V 3L9", signed_in.address

      get settings_account_path
      assert_select "#user_address_form input[name='user[address]'][value=?]", "12 Main St, Toronto ON M5V 3L9"
    end
  end

  test "the street address's zone comes before the browser's and the cell's: a Calgary postal code is Mountain" do
    params = card(number: "(647) 555-0157", address: "8 Ave SW, Calgary AB T2P 1J9").merge(time_zone: "America/Toronto")
    assert_equal BrowserTimeZone.rails_name("America/Edmonton"), zone_after(params)
  end

  test "signing up takes the same lookup: a province written out places her, whatever the cell" do
    assert_equal "Pacific Time (Canada)", zone_after(card(number: "(647) 555-0157", address: "100 Granville St, Vancouver, British Columbia"))
  end

  test "signing the card goes home to her card, not into /setup, and says the next step is in their email" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card

      assert_redirected_to root_path
      follow_redirect!
      assert_select ".home-card h2", signed_in.starter.name
      assert_select ".flash__message", "Signed. Check your email for what comes next."
    end
  end

  test "a spare in the street address's province is hers before an older one elsewhere, whatever the cell" do
    card_on do
      PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      PhoneNumberOrder.create!(number: "6045550101", state: "spare")
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(number: "(647) 555-0157", address: "100 Granville St, Vancouver BC V6C 1T2")

      assert_equal "6045550101", signed_in.starter.reload.phone_number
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
      assert_redirected_to root_path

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
      assert_redirected_to root_path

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

      assert_redirected_to root_path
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
      assert_select ".handle__field:has(#sign_up_number) .field__error", count: 0
      assert_select ".handle__field + #sign_up_number_error", "Use a 10-digit Canadian or US cell number."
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

        # The agent's number comes, the cell is confirmed: the hello text goes, the email not again.
        perform_enqueued_jobs(except: PhoneNumberOrderJob) do
          starter.take_ordered_number("4165550123")
          get "/setup"
          phone = person.reload.approval_phone
          assert phone.confirm(phone.code)
        end
        assert_equal 1, texts_in(@texts).count { it.start_with?("Hi, I'm") }
        assert_equal 1, ActionMailer::Base.deliveries.size
      end
    end
  end

  test "a cell outside the US and Canada signs up: the welcome email goes, no code is held or texted, and the line says so" do
    mailing do
      card_on do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
        person = signed_in

        assert_no_enqueued_jobs(only: PhoneNumberOrderJob) do
          perform_enqueued_jobs(except: PhoneNumberOrderJob) { patch sign_up_path, params: card(number: "+65 9123 4567") }
        end
        assert_redirected_to root_path
        assert_equal "marcosmith", person.reload.username
        assert_nil person.approval_phone
        assert_empty texts_in(@texts)
        assert_equal [ person.email ], ActionMailer::Base.deliveries.sole.to

        get "/setup"
        assert_select "p", ABROAD
      end
    end
  end

  test "under the cell, the line about texts shows for a number outside the US and Canada, and not for one in them" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      assert_select "#sign_up_abroad[hidden]", ABROAD

      patch sign_up_path, params: card(number: "+65 9123 4567", terms: "0")
      assert_select "#sign_up_abroad:not([hidden])", ABROAD
      assert_select "#sign_up_number_error", count: 0

      patch sign_up_path, params: card(number: "+1 604 555 0199", terms: "0")
      assert_select "#sign_up_abroad[hidden]", ABROAD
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
      assert_redirected_to root_path
      assert_empty texts_in(@texts), "nothing texted before a screen asks"

      get "/setup"
      waiting = "#{starter.name} is getting her phone number."
      assert_select "title", /\A#{Regexp.escape(waiting)}/
      assert_select "h1", waiting
      assert_select ".handle__intro p", count: 2
      assert_select "p", "When it’s ready, she’ll text a code to (604) 555-0199, and a box to type it in will appear here."
      assert_select "p", "You can close this page. The link to come back is in your email."
      assert_select "meta[http-equiv=refresh]"
      assert_empty texts_in(@texts)

      travel 91.seconds do
        get "/setup"
        assert_select ".handle__intro p", count: 2
        assert_select "p", "Still setting up her number. The code will come by text either way."
        assert_select "p", "You can close this page. The link to come back is in your email."
        assert_no_match(/a box to type it in/, response.body, "replaced, not added to")
      end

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
      assert person.approval_phone.reload.confirmed?
      assert_equal 1, texts_in(@texts).count { it.start_with?("Hi, I'm") }, "confirming sends the hello"
      follow_redirect!
      assert_select "h1", "Check your phone and your email."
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
      follow_redirect!

      assert_select ".flash__message", "Signed. Check your email for what comes next."
      assert_select ".home__step p", "One step left: type the code Robin texted to (604) 555-0199."
      assert_select ".home__step a[href=?]", setup_path, text: "Enter the code"

      perform_enqueued_jobs(except: PhoneNumberOrderJob) do
        patch settings_approval_phone_path, params: { approval_phone: { code: person.reload.approval_phone.code }, setup: 1 }
      end
      get root_path
      assert_select ".home__step", count: 0
    end
  end

  # Held: no number was free, so no code has gone yet (ApprovalPhone#held?), and home claims none: it comes once her number does.
  test "while the code is held for her number, home says it comes once her number is ready, with no link" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      patch sign_up_path, params: card(agent_name: "Robin")
      assert signed_in.approval_phone.held?
      follow_redirect!

      assert_select ".home-card h2", "Robin"
      assert_select ".home__step p", "One step left: Robin will text a code to (604) 555-0199 once her number is ready."
      assert_select ".home__step a", count: 0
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
        assert_equal [ "Hi, I'm #{starter.name}, your new assistant. Save this number.", "What should I take off your plate first?" ],
          texts_in(@texts).drop(1), "the hello at once, not at 08:00"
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

      assert_redirected_to root_path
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

      assert_redirected_to root_path
      starter = signed_in.starter
      assert_equal({}, starter.intake.to_h)
      assert_equal instructions, starter.instructions
      assert_equal "marcosmith", signed_in.username
    end
  end

  test "the card reads as written: the offer, each label in order, the pills, and no em dash or \"agent\"" do
    card_on do
      with_setting(:app, :starter_name, "Jane") do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")

        assert_select "p", "FORM NH-1 · STEP 2 OF 2"
        assert_select "p", "For the position of: your new office assistant."
        labels = css_select("form .handle__label").map { it.text.squish }
        assert_equal [ "What should we call her?", "Your name (the boss)", "Business name (optional)", "What kind of business? (optional)",
          "Your email", "Your username", "Your cell (Jane texts here)", "Your street address", "What should she take off your plate first? (optional, pick any)",
          "Anything she should know on day one? (optional)" ], labels
        assert_select "input[name='sign_up[business_name]'][placeholder='Marco Renovations']"
        assert_equal SignUp::KINDS, css_select("input[type=radio][name='sign_up[business_kind]']").map { it["value"] }
        assert_equal SignUp::TAKE_FIRST, css_select("input[type=checkbox][name='sign_up[take_first][]']").map { it["value"] }
        assert_select "textarea[name='sign_up[day_one]'][placeholder='Deposits are 50%. Never book on a Friday. Mrs. H likes a call.']"
        assert_select "p", "She asks before doing anything new. You can take any job back, any time. No card to start."
        assert_select "a[href='mailto:support@example.com']", "Talk to us."

        words = css_select(".handle").text
        assert_no_match(/\u2014/, words)
        assert_no_match(/\bagents?\b|\bAI\b|claude|gpt|gemini/i, words)
      end
    end
  end

  test "once the cell is confirmed, the offer page shows her first two texts as two bubbles" do
    card_on do
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
      person, starter = signed_in, signed_in.starter
      perform_enqueued_jobs(except: PhoneNumberOrderJob) do
        patch sign_up_path, params: card(take_first: [ "Scheduling" ])
        starter.take_ordered_number("4165550123")
        get "/setup"
        patch settings_approval_phone_path, params: { approval_phone: { code: person.reload.approval_phone.code }, setup: 1 }
      end
      follow_redirect!

      assert_equal [ "Hi, I'm #{starter.name}, your new assistant. Save this number.", "You said scheduling first. Want me to start there?" ],
        css_select(".setup__bubble").map { it.text.squish }
    end
  end

  # The card is paper whatever the system says, each tick box is a tap target with its words, and the boss's name is
  # signed on the line as it is typed (handle_controller).
  test "the card is light only, each tick box sits inside its words, and their name is signed on the line" do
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
      assert_select ".handle__signed", text: /Signed/ do
        assert_select "[data-handle-target=signature]", "Marco Example"
      end
    end
  end

  private
    def card(**fields)
      { sign_up: { name: "Marco Example", email: EMAIL.downcase, number: "6045550199", address: "12 Main Street",
        emergency_notice: "1", terms: "1" }.merge(fields) }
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

    # The starter's time zone once the card is sent with `params`.
    def zone_after(params)
      card_on do
        sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
        patch sign_up_path, params: params
        assert_redirected_to root_path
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

    def card_on(&block)
      with_setting(:app, :sign_up_card, true) { ordering_on(&block) }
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
