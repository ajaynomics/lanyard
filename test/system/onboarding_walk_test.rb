require "application_system_test_case"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# The self-serve onboarding walk, one test per step a tester checks, each from a
# real browser: a new person signs up on the card (APP__SIGN_UP_CARD) with a
# spare number bought ahead (PhoneNumberOrder), types back the code it texts,
# and meets her agent. voip.ms is stubbed (VoipmsTestHelper), mail goes to
# Action Mailer's test deliveries (EmailTestHelper), and the sidecar is
# stubbed; the agent's own calls arrive as the sidecar makes them
# (Invocation.receive).
class OnboardingWalkTest < ApplicationSystemTestCase
  include AgentTestHelper, CaldavTestHelper, EmailTestHelper, VoipmsTestHelper, PassboltTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  CELL = "6475550157"
  SPARE = "4165550100"
  EMAIL = "marco@example.com"
  SUPPORT = "support@example.com"
  ADDRESS = /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/
  SMS_TOKEN = "w" * 40
  ASK = /\A[^:]+: Allow (.+) to (.+)\? Reply YES (\d{4}) or NO\.\z/

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    ActionMailer::Base.deliveries.clear
    # Each text she sends is listed where voip.ms lists it, for the app to read back by its id (ApprovalTextReplyJob).
    @listed = []
    @texts = stub_voipms do |form|
      next { status: "success", sms: 23434 } unless form["method"] == "getSMS"
      listed = @listed.select { it["id"] == form["sms"] }
      listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
    end
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [] }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/subscriptions/}).to_return(body: { connected: false, version: 1 }.to_json)
  end
  teardown do
    remove_email_settings
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "1. sign up, the code comes by text, setup shows her card, and its Open link takes her to her card on home" do
    card_on do
      person = sign_up
      starter = person.starter.reload
      name = /\A#{Regexp.escape(starter.name)}\z/i

      sent = @texts.select { it["method"] == "sendSMS" && it["dst"] == CELL }
      assert sent.any? { it["message"].include?(@code) }, "the code went to her cell through voip.ms: #{sent.map { it["message"] }}"

      # The code takes her back to /setup (Settings::ApprovalPhonesController#update), which shows her agent's card.
      assert_current_path setup_path
      assert_selector "h1", text: "Check your email."
      within ".agent-card##{dom_id(starter, :card)}" do
        assert_selector ".agent-card__name", text: name
        assert_text starter.phone_label
        click_link "Open"
      end

      # The card's Open link goes to her card on home.
      assert_current_path root_path
      assert_selector ".home-card##{dom_id(starter, :home)} h2", text: name
      assert_selector ".home-card", text: starter.phone_label
    end
  end

  test "2. the welcome email comes from her agent's own address, not the install's no-reply or support" do
    with_setting(:app, :mailer_from, "Example <no-reply@x.test>") do
      card_on do
        person = sign_up
        perform_enqueued_jobs(only: MailDeliveryJob)
        starter = person.starter.reload

        welcome = welcome_mail(starter)
        assert starter.email_address, "her agent has an address of her own"
        assert_equal [ starter.email_address ], welcome.from
        assert_equal starter.name, welcome[:from].display_names.first
        assert_not_includes welcome.from, "no-reply@x.test"
        assert_not_includes welcome.from, SUPPORT
        assert_equal [ person.email ], welcome.to
      end
    end
  end

  test "3. her owner's email and text are each answered with send_email and send_text, sent at once, with no card on screen" do
    card_on do
      person = sign_up
      starter = person.starter.reload
      at_her_noon(starter) do
        conversation = starter.conversation
        conversation.update!(durable_id: "12") unless conversation.durable_id
        thread = Regexp.escape(conversation.durable_id)
        told = []
        stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/#{thread}/submissions\z}).to_return { |request|
          told << JSON.parse(request.body)
          { status: 202, body: { id: told.size, status: "queued" }.to_json } }
        ActionMailer::Base.deliveries.clear

        # By email: she mails her agent, who answers in its thread.
        receive_inbound_email_from_mail(from: "Marco Example <#{person.email}>", to: starter.email_address, subject: "Walk test",
          body: "Are you there?", message_id: "walk-test@example.com")
        assert_includes told.last.to_h["content"].to_s, "Are you there?", "her mail reached her agent's thread"
        mailed = agent_calls(conversation, "send_email", { "to" => [ person.email ], "subject" => "Re: Walk test", "body" => "Yes, here.",
          "in_reply_to" => "walk-test@example.com" }, "c-mail")
        assert_not mailed.awaiting_person?, "her owner's own thread raises no card"
        perform_enqueued_jobs(only: InvocationCallJob)
        reply = ActionMailer::Base.deliveries.find { it.subject == "Re: Walk test" }
        assert reply, "the reply was sent"
        assert_equal [ person.email ], reply.to
        assert_equal "walk-test@example.com", reply.in_reply_to

        # By text: she texts her agent from her cell, who texts back.
        TextReceiveJob.perform_now("900", from: CELL, to: starter.phone_number, body: "And by text?", at: Time.current)
        assert_includes told.last.to_h["content"].to_s, "And by text?", "her text reached her agent's thread"
        texted = agent_calls(conversation, "send_text", { "to" => CELL, "body" => "Here too." }, "c-text")
        assert_not texted.awaiting_person?, "her owner's own text raises no card"
        perform_enqueued_jobs(only: InvocationCallJob)
        assert_includes texts_in(@texts.select { it["dst"] == CELL && it["did"] == starter.phone_number }), "Here too."

        assert_empty conversation.invocations.reload.select(&:awaiting_person?)
        stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/#{thread}/entries}).to_return(body: { entries: [
          { id: "1", entryId: 1, role: "user", content: "Are you there?" },
          { id: "2", entryId: 2, role: "assistant", content: "Yes, here.", toolCalls: [ { id: "c-mail", name: "send_email" } ] },
          { id: "3", entryId: 3, role: "user", content: "And by text?" },
          { id: "4", entryId: 4, role: "assistant", content: "Here too.", toolCalls: [ { id: "c-text", name: "send_text" } ] }
        ], cursor: 4, more: false }.to_json)
        conversation.reload.sync!

        visit conversation_path(conversation)
        assert_selector "#composer"
        assert_text "Here too."
        assert_no_selector ".approval"
        assert_no_text "Allow send email?"
        assert_no_text "Allow send text?"
      end
    end
  end

  test "4. the browser's time zone, not the cell's, is her account's and her agent's" do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "America/Vancouver")
    card_on do
      person = sign_up
      vancouver = BrowserTimeZone.rails_name("America/Vancouver")

      assert_not_equal BrowserTimeZone.rails_name("America/Toronto"), vancouver, "her 647 cell would say Toronto"
      assert_equal vancouver, person.reload.browser_time_zone
      assert_equal vancouver, person.starter.reload.time_zone
    end
  ensure
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
  end

  test "5. every help line on the sign-up, code and home pages is support@example.com, and no other address" do
    card_on do
      start_sign_up
      assert_only_support_addresses("the sign-up card", required: true)

      send_card
      assert_only_support_addresses("the code page")

      person = type_code
      assert_selector "h1", text: "Check your email."
      assert_only_support_addresses("the page after the code", required: true, allowed: [ person.starter.reload.email_address ])

      visit root_path
      assert_selector ".home-card"
      assert_only_support_addresses("home", allowed: [ person.starter.email_address ])
    end
  end

  test "a. with no zone from the browser, a 647 cell makes her account and agent Toronto's" do
    card_on do
      person = sign_up(browser_zone: false)
      toronto = BrowserTimeZone.rails_name("America/Toronto")

      assert_equal "Eastern Time (US & Canada)", toronto
      assert_equal toronto, person.reload.browser_time_zone
      assert_equal toronto, person.starter.reload.time_zone
    end
  end

  test "b. the welcome email (#980) goes once, from the address her card on home shows" do
    card_on do
      person = sign_up
      perform_enqueued_jobs(only: MailDeliveryJob)
      starter = person.starter.reload

      visit root_path
      shown = find(".home-card##{dom_id(starter, :home)} a.button[href^='mailto:']", text: "Email her")[:href].delete_prefix("mailto:")
      welcome = welcome_mail(starter)
      assert_equal 1, ActionMailer::Base.deliveries.count { it.subject == welcome.subject }, "sent once"
      assert_equal [ shown ], welcome.from
      assert_equal "#{starter.name} <#{shown}>", welcome[:from].to_s
    end
  end

  test "d. STOP from her cell gets one confirmation and stops her agent's texts to it; START turns them back on" do
    card_on do
      person = sign_up
      starter = person.starter.reload
      at_her_noon(starter) do
        conversation = starter.conversation
        conversation.update!(durable_id: "12") unless conversation.durable_id
        told = []
        stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/submissions\z}).to_return { |request|
          told << JSON.parse(request.body)
          { status: 202, body: { id: told.size, status: "queued" }.to_json } }
        to_cell = -> { texts_in(@texts.select { it["dst"] == CELL && it["did"] == starter.phone_number }) }

        TextReceiveJob.perform_now("901", from: CELL, to: starter.phone_number, body: " Arrêt ", at: Time.current)
        assert_equal Agent::IncomingText.fill(Agent::IncomingText::STOPPED.fetch("ARRÊT")), to_cell.call.last
        assert_empty told, "a stop asks nothing of her agent"

        texted = agent_calls(conversation, "send_text", { "to" => CELL, "body" => "Still there?" }, "c-stopped")
        perform_enqueued_jobs(only: InvocationCallJob)
        assert_match "#{CELL} texted STOP", texted.reload.error.to_s
        assert_not_includes to_cell.call, "Still there?"

        TextReceiveJob.perform_now("902", from: CELL, to: starter.phone_number, body: "START", at: Time.current)
        assert_equal Agent::IncomingText::STARTED.map { Agent::IncomingText.fill(it) }, to_cell.call.last(Agent::IncomingText::STARTED.size)
        agent_calls(conversation, "send_text", { "to" => CELL, "body" => "Back again." }, "c-started")
        perform_enqueued_jobs(only: InvocationCallJob)
        assert_equal "Back again.", to_cell.call.last

        visit conversation_path(conversation)
        assert_selector "#composer"
        assert_no_selector ".approval"
      end
    end
  end

  # Short texts go via sendSMS while they fit; longer replies go whole via sendMMS.
  test "e. a long reply to her cell arrives whole as one MMS, its lines intact, from the one call" do
    card_on do
      person = sign_up
      starter = person.starter.reload
      at_her_noon(starter) do
        conversation = starter.conversation
        texts_to_anyone = -> { texts_in(@texts.select { it["did"] == starter.phone_number }) }
        lines = [ "Your dentist moved you to Thursday at 3.", "1. It's on your calendar.",
          "2. A reminder goes the night before, so you have time to sort out the drive.",
          "3. The clinic has your new number.", "Reply if 3 is a bad time, and I'll find another slot this week." ]
        body = lines.join("\n")
        assert_operator body.length, :>, 160
        before = texts_to_anyone.call.size

        agent_calls(conversation, "send_text", { "to" => CELL, "body" => body }, "c-long")
        perform_enqueued_jobs(only: InvocationCallJob)
        sent_forms = @texts.select { it["did"] == starter.phone_number }.drop(before)
        assert_equal [ [ CELL, "sendMMS", body ] ], sent_forms.map { it.values_at("dst", "method", "message") }, "one whole MMS to her cell alone"

        visit conversation_path(conversation)
        assert_selector "#composer"
      end
    end
  end

  # Her texts come in as voip.ms sends them: its SMS URL callback, GET /sms/:token, then each read back by its id.
  test "f. the code on /setup, texted from her cell, confirms it; her agent's hello is texted to it next" do
    card_on do
      start_sign_up
      send_card
      person = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in
      starter = person.starter.reload
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
      phone = person.approval_phone.reload
      assert_equal [ phone.code_text ], texts_to_cell(starter), "her code, as it is texted today"

      # Within the code's ten minutes (ApprovalPhone::CODE_LASTS).
      texts_in_from_cell(starter, phone.code_to_text)
      assert phone.reload.confirmed?, "the code the screen shows, texted from her cell, confirmed it"
      assert_selector "h1", text: "Check your email."

      perform_enqueued_jobs(only: WelcomeJob)
      hello = texts_to_cell(starter).drop(1)
      assert_equal [ Agent::IncomingText.fill(Agent::Welcome::OPT_IN) ], hello, "her agent said hello by text, once"
    end
  end

  test "g. YES with the code from her cell allows the card her agent texted her, and says so" do
    card_on do
      person = sign_up
      starter = person.starter.reload
      starter.update!(asks_every_text: true)
      person.update!(when_missed: "text")
      at_her_noon(starter) do
        conversation = starter.conversation
        texted_before(starter, "4165550199")
        before = texts_to_cell(starter).size
        invocation = perform_enqueued_jobs(only: ApprovalTextJob) { agent_calls(conversation, "send_text", { "to" => "4165550199", "body" => "Your parcel is here." }, "c-ask") }
        ask = texts_to_cell(starter).drop(before).first
        code = ask.to_s[ASK, 3]
        assert code, "the card was texted to her cell: #{ask.inspect}"

        texts_in_from_cell(starter, "Yes #{code}")
        assert invocation.reload.approved?
        assert_equal person, invocation.approval.decided_by
        assert_equal "Got it. #{starter.name} is going ahead.", texts_to_cell(starter).last
      end
    end
  end

  test "h. HELP from her cell gets who her agent is and where help is; STOP gets one confirmation; neither reaches her thread" do
    card_on do
      person = sign_up
      starter = person.starter.reload
      at_her_noon(starter) do
        conversation = starter.conversation
        conversation.update!(durable_id: "12") unless conversation.durable_id
        told = []
        stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/submissions\z}).to_return { |request|
          told << JSON.parse(request.body)
          { status: 202, body: { id: told.size, status: "queued" }.to_json } }

        texts_in_from_cell(starter, "help")
        helped = texts_to_cell(starter).last
        assert_includes helped, "texts from your assistant at"
        assert_includes helped, SUPPORT

        texts_in_from_cell(starter, "STOP")
        assert_equal Agent::IncomingText.fill(Agent::IncomingText::ENGLISH_STOPPED), texts_to_cell(starter).last
        assert_empty told, "neither asks anything of her agent"
      end
    end
  end

  # A text with a link is the one most likely to pass a stand-in and fail on a phone: each part voip.ms takes is one SMS (VoipmsTestHelper.too_long?).
  test "i. a card that needs her agent's screen texts her a link to it, whole in one SMS, which opens the screen" do
    card_on do
      person = sign_up
      starter = person.starter.reload
      starter.update!(asks_every_text: true)
      person.update!(when_missed: "text")
      starter.create_computer!(provider: "sprites", state: "on")
      install_fake_passbolt
      at_her_noon(starter) do
        before = texts_to_cell(starter).size
        perform_enqueued_jobs(only: ApprovalTextJob) { agent_calls(starter.conversation, "sign_in_with_saved_password", { "name" => "Bank" }, "c-screen") }
        sent = @texts.select { it["dst"] == CELL && it["did"] == starter.phone_number }.drop(before)
        ask, link = texts_in(sent)
        assert_match ASK, ask
        url = link.to_s[%r{\ASee #{Regexp.escape(starter.name)}'s screen live for 10 minutes: (http\S+/screen_passes/[A-Za-z0-9]+)\z}, 1]
        assert url, link.inspect
        assert sent.none? { VoipmsTestHelper.too_long?(it["message"]) }, "each text is one SMS voip.ms takes"
      end
    ensure
      remove_fake_passbolt
    end
  end

  test "c. her card on home shows her calendar and her reminders" do
    card_on do
      person = sign_up
      starter = person.starter.reload
      install_caldav(username: "agent-#{starter.id}", password: "app-password")
      starter.update!(caldav_username: "agent-#{starter.id}", caldav_password: "app-password")
      calendar_event "dentist", "Dentist", 2.days.from_now.utc.change(hour: 15)
      reminder "permit", "Renew the parking permit", due: 3.days.from_now.utc.change(hour: 17)

      visit root_path
      within ".home-card##{dom_id(starter, :home)}" do
        assert_selector "h3", text: /\Aher calendar\z/i
        assert_selector ".home-calendar__events li strong", text: "Dentist"
        assert_selector "h4", text: /\Aher reminders\z/i
        assert_selector ".home-calendar__reminders li strong", text: "Renew the parking permit"
        assert_no_text "Her calendar isn’t set up yet."
        assert_no_text "No events coming up."
        assert_no_text "No open reminders."
      end
    end
  ensure
    remove_caldav
  end

  test "d. her card asks to connect Google Calendar when she has no events and says no open reminders" do
    card_on do
      person = sign_up
      starter = person.starter.reload
      install_caldav(username: "agent-#{starter.id}", password: "app-password")
      starter.update!(caldav_username: "agent-#{starter.id}", caldav_password: "app-password")

      visit root_path
      within ".home-card##{dom_id(starter, :home)}" do
        assert_selector ".home-calendar__none a[href='#{workspace_connectors_path(starter.workspace)}']",
          text: "Connect Google Calendar to see her week here."
        assert_no_text "No events coming up."
        assert_selector "h4", text: /\Aher reminders\z/i
        assert_selector ".home-calendar__none", text: "No open reminders."
        assert_no_text "Her calendar isn’t set up yet."
      end
    end
  ensure
    remove_caldav
  end

  # The live case, 7 Dec 2026 (Jane, walk-1720): "remind me in 2 minutes to
  # stretch" by text from her confirmed cell made a Routine row the alarm
  # clock never reads, so nothing fired. The reminder is a task with an alarm
  # in her agent's calendar, and when it is due her agent is mailed and texts her.
  test "d. 'remind me in 2 minutes to stretch' by text: a reminder in her calendar, and at its time a text saying stretch" do
    card_on do
      person = sign_up
      starter = person.starter.reload
      install_caldav(username: "agent-#{starter.id}", password: "app-password")
      starter.update!(caldav_username: "agent-#{starter.id}", caldav_password: "app-password", alarms_read_until: Time.current)
      conversation = starter.conversation
      conversation.update!(durable_id: "12") unless conversation.durable_id
      told = []
      stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/#{Regexp.escape(conversation.durable_id)}/submissions\z}).to_return { |request|
        told << JSON.parse(request.body)
        { status: 202, body: { id: told.size, status: "queued" }.to_json } }
      ActionMailer::Base.deliveries.clear

      # At night in her zone: what she asked to be reminded of comes at its time.
      night = ActiveSupport::TimeZone[starter.time_zone].now.tomorrow.change(hour: 22)
      due = (night + 2.minutes).in_time_zone(starter.time_zone).change(sec: 0) + 1.minute
      arguments = { "at" => due.strftime("%Y-%m-%dT%H:%M"), "prompt" => "Text your owner: stretch." }
      travel_to(night) do
        TextReceiveJob.perform_now("901", from: CELL, to: starter.phone_number, body: "remind me in 2 minutes to stretch", at: Time.current)
        assert_includes told.last.to_h["content"].to_s, "remind me in 2 minutes to stretch"
        asked = agent_calls(conversation, "add_routine", arguments, "c-remind")
        if asked.awaiting_person?
          visit approval_path(asked)
          click_on "Yes, this once"
          wait_until("the reminder to be allowed") { asked.reload.approved? || !asked.awaiting_person? }
        end
        agent_calls(conversation, "add_routine", arguments, "c-remind")
        perform_enqueued_jobs(only: InvocationCallJob)
      end

      task = caldav_item("tasks", @caldav_items["tasks"].keys.sole).todos.sole
      assert_equal due.utc, task.due.value.utc
      assert_equal 1, task.alarms.size, "a reminder at its time"
      assert_empty Routine.all # tenancy-ok: no row anywhere

      travel_to(due + 30.seconds) { perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now } }
      reminder = ActionMailer::Base.deliveries.find { it.to == [ starter.email_address ] }
      assert reminder, "the clock mailed her agent's own address"
      # Her alarm's turn, and the text she sends in it, after it: at its time.
      travel_to(due + 40.seconds) do
        receive_inbound_email_from_source(reminder.to_s)
        assert_includes told.last.to_h["content"].to_s, "Text your owner: stretch.", "the reminder woke her agent"

        texted = agent_calls(conversation, "send_text", { "to" => CELL, "body" => "stretch" }, "c-stretch")
        assert_not texted.awaiting_person?, "a text to her own cell raises no card"
        perform_enqueued_jobs(only: InvocationCallJob)
      end
      assert_includes texts_in(@texts.select { it["dst"] == CELL && it["did"] == starter.phone_number }), "stretch", "her reminder at night arrives at its time"
    end
  ensure
    remove_caldav
  end

  private
    # The whole walk: the card, its code by text, the code typed back. Her
    # browser's zone goes with the card unless `browser_zone` is false.
    def sign_up(browser_zone: true)
      start_sign_up
      send_card(browser_zone:)
      type_code
    end

    def start_sign_up
      PhoneNumberOrder.create!(number: SPARE, state: "spare")
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example", ordinary: false)
      assert_selector "h1", text: "Shortest hiring process you’ll ever run."
      wait_for_settled_turbo
    end

    def send_card(browser_zone: true)
      zone = find("input[name=time_zone]", visible: :all)
      assert zone.value.present?, "the browser filled in its zone" if browser_zone
      page.execute_script("document.querySelector('input[name=time_zone]').value = ''") unless browser_zone
      fill_in "sign_up_number", with: "(647) 555-0157"
      check "sign_up_texts" # her agent texts her cards and its hello (10DLC): she agrees
      check "sign_up_emergency_notice"
      check "sign_up_terms"
      click_on "Sign the offer"
      # Home, her card; the code box is on the setup page the welcome email links.
      assert_selector ".home-card h2"
      visit "/setup"
      starter = User.find_by!(oidc_sub: "77").starter # tenancy-ok: the test reads the person it signed in
      assert_selector "h1", text: "#{starter.name} just texted you a code."
    end

    def type_code
      person = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
      @code = person.approval_phone.reload.code
      assert @code, "a code was made for her cell"
      wait_for_settled_turbo
      fill_in "Code", with: @code
      click_on "Confirm my cell"
      wait_until("her cell to be confirmed") { person.approval_phone.reload.confirmed? }
      person
    end

    def texts_to_cell(agent) = texts_in(@texts.select { it["dst"] == CELL && it["did"] == agent.phone_number })

    # A text from her cell to `agent`, as voip.ms tells of it: listed under its id, and its callback to the real route.
    def texts_in_from_cell(agent, body)
      id = (9000 + @listed.size).to_s
      @listed << { "id" => id, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1", "did" => agent.phone_number, "contact" => CELL, "message" => body }
      with_setting(:voipms, :sms_token, SMS_TOKEN) do
        response = Rack::MockRequest.new(Rails.application).get(text_webhook_path(SMS_TOKEN, id: id, from: CELL, to: agent.phone_number, message: body,
          date: Time.current.utc.strftime("%Y-%m-%d %H:%M:%S")))
        assert_equal [ 200, "ok" ], [ response.status, response.body ]
      end
      # Each read back may queue the next (TextReceiveJob, the answer's text): a few rounds, never more,
      # so a job that queues itself again fails here instead of hanging the run.
      jobs = [ ApprovalTextReplyJob, TextReceiveJob, ApprovalTextJob ]
      waiting = -> { enqueued_jobs.select { it["job_class"].in?(jobs.map(&:name)) } }
      5.times { perform_enqueued_jobs(only: jobs) if waiting.call.any? }
      assert_empty waiting.call.map { it["job_class"] }, "her text's jobs still queued after five rounds: one queues itself again"
    end

    def welcome_mail(agent)
      ActionMailer::Base.deliveries.find { it.subject == "I'm #{agent.name}, your new assistant" }.tap { assert it, "the welcome email was sent" }
    end

    # The agent's call as the sidecar makes it, and the invocation it made.
    def agent_calls(conversation, tool, arguments, call_id)
      conversation.reload
      payload = invocation_payload(conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
      conversation.invocations.find_by!(call_id: call_id)
    end

    # Every address the page shows or links is support@example.com, her own, or one of `allowed` (her agent's).
    def assert_only_support_addresses(where, required: false, allowed: [])
      mailtos = all("a[href^='mailto:']", visible: :all).map { it[:href].delete_prefix("mailto:").split("?").first }
      shown = (page.text.scan(ADDRESS) + mailtos).map(&:downcase).uniq
      assert_empty shown - [ SUPPORT, EMAIL, *allowed.compact.map(&:downcase) ], "#{where} names another address"
      assert_includes shown, SUPPORT, "#{where} says where to get help" if required
    end

    def calendar_event(id, title, at)
      caldav_put "calendar", id, <<~ICS.gsub("\n", "\r\n")
        BEGIN:VCALENDAR
        VERSION:2.0
        PRODID:-//Example//EN
        BEGIN:VEVENT
        UID:#{id}
        DTSTAMP:20261201T120000Z
        DTSTART:#{at.strftime("%Y%m%dT%H%M%SZ")}
        SUMMARY:#{title}
        END:VEVENT
        END:VCALENDAR
      ICS
    end

    def reminder(id, title, due:)
      caldav_put "tasks", id, <<~ICS.gsub("\n", "\r\n")
        BEGIN:VCALENDAR
        VERSION:2.0
        PRODID:-//Example//EN
        BEGIN:VTODO
        UID:#{id}
        DTSTAMP:20261201T120000Z
        DUE:#{due.strftime("%Y%m%dT%H%M%SZ")}
        STATUS:NEEDS-ACTION
        SUMMARY:#{title}
        END:VTODO
        END:VCALENDAR
      ICS
    end

    # A send checked here goes at the next noon in her zone, never wherever
    # the clock happens to be.
    def at_her_noon(agent, &)
      zone = ActiveSupport::TimeZone[agent.time_zone]
      noon = zone.now.change(hour: 12)
      travel_to(noon.past? ? noon + 1.day : noon, &)
    end

    def card_on(&block)
      with_setting(:app, :sign_up_card, true) do
        with_setting(:voipms, :order, true) do
          with_setting(:voipms, :order_cap, 5) do
            with_setting(:voipms, :order_routing, "account:100001_agents") do
              with_setting(:voipms, :order_pop, "16", &block)
            end
          end
        end
      end
    end
end
