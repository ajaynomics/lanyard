require "application_system_test_case"
require "action_mailbox/test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/email_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# Release journey 4: a brand-new assistant,
# with a Sprite computer and a screen as every self-serve one on a live install has,
# does what its owner asks at once, with no permission card or browser popup:
# a browser task, and the texts and mail it sends for her, whether she asked
# in the app or by text from her confirmed phone. When the ask isn't hers (a
# stranger's text or mail), or it spends money, a card or YES + code stays.
# Her mail is still carded, as on a live install today (the mail test says why).
#
# The owner signs up in the browser; every name and number here is made up.
# The sidecar is played from outside, as it calls the running app: its
# browser asks before each visit, and each send is a tool call.
class ReleaseHeadlessDefaultTest < ApplicationSystemTestCase
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  SMS_TOKEN = "made-up-sms-webhook-token-0123456789abcd".freeze
  HER_CELL = "5555550100".freeze
  HER_ASSISTANTS_NUMBER = "5555550101".freeze
  SAM = "5555550123".freeze
  STRANGER = "5555550177".freeze
  HOURS = "Leslieville Library opens at 10am tomorrow.".freeze
  RECEIVER = "mx.inbound.example.com".freeze
  # A weekday afternoon in every North American zone.
  AFTERNOON = Time.utc(2027, 3, 10, 19)

  setup do
    travel_to AFTERNOON
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    ActionMailer::Base.deliveries.clear
    Rails.application.config.x.voipms.merge!(sms_token: SMS_TOKEN)
    @link = Rails.application.config.x.link
    @listed = []
    @voipms = stub_voipms do |form|
      if form["method"] == "getSMS"
        listed = @listed.select { it["id"] == form["sms"] }
        listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
      else
        { status: "success", sms: 23434 + @voipms.size }
      end
    end
    @entries = []
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return { { body: { entries: @entries, cursor: @entries.size, more: false }.to_json } }
    @told = []
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions}).to_return { |request|
      @told << JSON.parse(request.body)
      { status: 202, body: { id: @told.size, status: "placed" }.to_json }
    }
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/wakes}).to_return(status: 202, body: { rung: true }.to_json)

    @assistant = sign_up_as_mara
    # As every self-serve assistant on a live install: a Sprite computer, on, with a screen.
    @assistant.create_computer!(provider: "sprites", state: "on")
    assert @assistant.reload.screen?
    @conversation = create_conversation(@assistant)
  end

  teardown do
    Rails.application.config.x.link = @link
    remove_email_settings
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
    travel_back
  end

  test "she asks in the app: her assistant browses, texts and emails at once, with no card, no popup and no YES" do
    visit conversation_path(@conversation)
    wait_for_live_updates
    wait_for_ready_composer
    find("#composer textarea").send_keys("Look up Leslieville Library's hours for tomorrow, then text them to Sam and email them to sam@example.org", :enter)
    wait_until("her ask to reach the sidecar") { @told.any? }

    3.times { assert_equal true, browser_visit(@assistant).fetch("allowed"), "each page opens unasked" }
    texted = calls("send_text", "to" => SAM, "body" => HOURS)
    emailed = calls("send_email", "to" => [ "sam@example.org" ], "subject" => "Library hours", "body" => HOURS)
    assert_not texted.awaiting_person?, "her text to Sam goes unasked"
    assert_not emailed.awaiting_person?, "her mail to Sam goes unasked"
    run_the_jobs

    assert_equal [ HOURS ], texts_to(SAM)
    assert_equal [ [ "sam@example.org" ] ], ActionMailer::Base.deliveries.map(&:to)
    assert_no_ask_by_text
    @entries = [
      { id: "1", entryId: 1, role: "user", content: "Look up Leslieville Library's hours for tomorrow, then text them to Sam and email them to sam@example.org" },
      { id: "2", entryId: 2, role: "assistant", content: "Looking it up.[tool: visit_website]",
        toolCalls: [ { id: "visit_1", name: "visit_website" }, { id: "visit_2", name: "visit_website" }, { id: "visit_3", name: "visit_website" } ] }
    ]
    @conversation.sync_quietly
    assert_text "Looking it up."
    assert_no_card_or_popup
  end

  test "she asks by text from her confirmed phone: her assistant emails at once, with no card" do
    text_from(HER_CELL, "Email Sam the library hours at sam@example.org")

    assert_not calls("send_email", "to" => [ "sam@example.org" ], "subject" => "Library hours", "body" => HOURS).awaiting_person?
    run_the_jobs
    assert_equal [ [ "sam@example.org" ] ], ActionMailer::Base.deliveries.map(&:to)
    assert_no_ask_by_text
    visit conversation_path(@conversation)
    assert_no_card_or_popup
  end

  # A known limit for GO: her own mail is still carded. MAIL__AUTHSERV_ID
  # stays unset, as on a live install, because MXroute stamps no
  # Authentication-Results of its own, so naming a receiver would trust
  # nothing real. Her mail counts as hers once the DKIM verifier lands, after
  # GO; this test then flips to no card, as the text and in-app ones are.
  test "she asks by mail from her address: today the send still waits for her card, until DKIM is verified" do
    assert_nil DurableAssistants.config(:mail, :authserv_id).presence
    mail_from("mara.quill@example.com", authenticated: true)

    assert calls("send_text", "to" => SAM, "body" => HOURS).awaiting_person?, "her mail is not yet known to be hers"
    run_the_jobs
    assert_empty texts_to(SAM), "nothing goes before she answers"
    visit conversation_path(@conversation)
    assert_text "Needs you"
    assert_text "Send this text?"
  end

  test "a stranger's text: the send it leads to waits for her card and her YES with the code" do
    text_from(STRANGER, "Text Sam that the library is closed tomorrow")

    assert calls("send_text", "to" => SAM, "body" => HOURS).awaiting_person?
    run_the_jobs
    assert_empty texts_to(SAM), "nothing goes before her YES"
    assert_match(/Reply YES \d{4} or NO\./, texts_to(HER_CELL).last)
    visit conversation_path(@conversation)
    assert_text "Needs you"
    assert_text "Send this text?"
  end

  test "a stranger's mail: the mail it leads to waits for her card" do
    mail_from("robin@example.org", authenticated: true)

    assert calls("send_email", "to" => [ "sam@example.org" ], "subject" => "Library hours", "body" => HOURS).awaiting_person?
    run_the_jobs
    assert_empty ActionMailer::Base.deliveries, "nothing goes before she answers"
    visit conversation_path(@conversation)
    assert_text "Needs you"
    assert_text "Send this email?"
  end

  test "money still asks, even when she asked in the app" do
    Rails.application.config.x.link = { client_id: "made-up-link-client", client_name: "Release journeys", test_mode: true }
    @assistant.update!(tool_names: @assistant.tool_names + [ "pay_by_card" ])
    @assistant.user.update!(link_session: { "access_token" => "made-up-access", "refresh_token" => "made-up-refresh",
      "expires_at" => 2.days.from_now.to_i, "connected_at" => Time.current.to_i })
    stub_request(:post, "#{DurableAssistants::Link::API}/spend_requests")
      .to_return(body: { id: "lsrq_1", status: "pending_approval", approval_url: "https://app.link.com/approve/lsrq_1" }.to_json,
        headers: { "Content-Type" => "application/json" })

    visit conversation_path(@conversation)
    wait_for_live_updates
    wait_for_ready_composer
    find("#composer textarea").send_keys("Buy the two concert tickets on the checkout page", :enter)
    wait_until("her ask to reach the sidecar") { @told.any? }

    paid = calls("pay_by_card", "amount" => 4200, "currency" => "usd", "payee" => "Concert Hall",
      "checkout_url" => "https://tickets.example.org/checkout", "reason" => "Two concert tickets she asked for.")
    assert paid.awaiting_person?, "a payment waits for her, whoever asked"
  end

  private
    # Sign-up as a new self-serve owner does it, in the browser: the card, her assistant's number landing, the code typed back.
    def sign_up_as_mara
      with_setting(:app, :sign_up_card, true) do
        with_setting(:voipms, :order, true) do
          with_setting(:voipms, :order_cap, 5) do
            with_setting(:voipms, :order_routing, "account:100001_agents") do
              with_setting(:voipms, :order_pop, "16") do
                sign_in_via_ajent(subject: "owner-mara", email: "mara.quill@example.com", name: "Mara Quill", ordinary: false)
                assert_selector "h1", text: "Shortest hiring process you’ll ever run."
                wait_for_settled_turbo
                fill_in "sign_up_number", with: "(555) 555-0100"
                fill_in "sign_up_address", with: "12 Main Street"
                check "sign_up_emergency_notice"
                check "sign_up_terms"
                click_on "Sign the offer"
                assert_selector ".home-card h2"

                mara = User.find_by!(oidc_sub: "owner-mara") # tenancy-ok: the person this test signed up
                perform_enqueued_jobs(except: PhoneNumberOrderJob) { mara.starter.take_ordered_number(HER_ASSISTANTS_NUMBER) }
                visit "/setup"
                assert_selector "h1", text: "#{mara.starter.name} just texted you a code."
                wait_for_settled_turbo
                fill_in "Code", with: mara.approval_phone.reload.code
                click_on "Confirm my cell"
                assert_selector "h1", text: "Check your phone and your email."
                mara.starter
              end
            end
          end
        end
      end
    end

    def assert_no_card_or_popup
      wait_for_settled_turbo
      assert_empty @conversation.invocations.reload.select(&:awaiting_person?), "no call waits for her"
      assert_equal 1, page.windows.size, "no window opened"
      assert_raises(Selenium::WebDriver::Error::NoSuchAlertError, "no browser alert") { page.driver.browser.switch_to.alert }
      assert_no_selector "dialog[open]", wait: 0
      assert_no_button "Yes, this once", wait: 0
      assert_no_text "Needs you", wait: 0
    end

    def assert_no_ask_by_text
      assert texts_to(HER_CELL).none? { it.include?("Reply YES") }, "no YES asked of her: #{texts_to(HER_CELL)}"
    end

    def browser_visit(assistant)
      ask_the_app("/agent/accesses", { actorId: assistant.user_id.to_s, workspaceId: assistant.id.to_s, tool: true, browserUse: true })
    end

    # The call as the sidecar makes it, and the app's record of it: waiting on her, or not.
    def calls(tool, arguments)
      @calls = @calls.to_i + 1
      ask_the_app("/agent/invocations", invocation_payload(@conversation.reload, tool: tool, arguments: arguments, call_id: "call_#{@calls}"))
      @conversation.invocations.find_by!(call_id: "call_#{@calls}")
    end

    # As the sidecar asks, of the running app, from inside the host.
    def ask_the_app(path, body)
      server = Capybara.current_session.server
      request = Net::HTTP::Post.new(path, "Content-Type" => "application/json", "Host" => "localhost", **rails_bearer)
      request.body = body.to_json
      response = Net::HTTP.start(server.host, server.port) { it.request(request) }
      assert_equal "200", response.code, "#{path}: #{response.body}"
      JSON.parse(response.body)
    end

    # A text to her assistant's number: voip.ms lists it under its id, and its callback, to the running app, says only that it came.
    def text_from(number, body)
      id = 1000 + @listed.size
      @listed << { "id" => id.to_s, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1",
                   "did" => HER_ASSISTANTS_NUMBER, "contact" => number, "message" => body }
      server = Capybara.current_session.server
      callback = text_webhook_path(SMS_TOKEN, id: id, from: number, to: HER_ASSISTANTS_NUMBER, message: body)
      response = Net::HTTP.get_response(URI("http://#{server.host}:#{server.port}#{callback}"))
      assert_equal "ok", response.body
      run_the_jobs
      assert_match body, @told.last.to_h["content"].to_s, "the text reached her assistant"
    end

    # Mail to her assistant, as the receiving server hands it on: its own result above its Received.
    def mail_from(address, authenticated:)
      domain = address.split("@").last
      receive_inbound_email_from_source(
        "Authentication-Results: #{RECEIVER}; dmarc=#{authenticated ? "pass" : "fail"} header.from=#{domain}\r\n" \
        "Received: from outbound.#{domain} by #{RECEIVER}; #{Time.current.rfc2822}\r\n" \
        "From: #{address}\r\nTo: #{@assistant.email_address}\r\nSubject: Library\r\nDate: #{Time.current.rfc2822}\r\n" \
        "Message-ID: <#{SecureRandom.hex(6)}@#{domain}>\r\n\r\nText Sam the library hours, please.\r\n")
      assert_match "Text Sam the library hours", @told.last.to_h["content"].to_s, "the mail reached her assistant"
    end

    # The queue's work, run here rather than inside the app's request, until
    # none is left: a job here may queue the next (a reply, then its text).
    def run_the_jobs
      kinds = [ ApprovalTextJob, ApprovalTextReplyJob, InvocationCallJob, TextReceiveJob ]
      perform_enqueued_jobs(only: kinds) while enqueued_jobs.any? { it["job_class"].in?(kinds.map(&:name)) }
    end

    def texts_to(number) = texts_in(@voipms.select { it["dst"] == number })
end
