require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# First outbound text to a number that never texted an agent requires either
# (a) that the number texted in first, or (b) owner-confirmed verbal consent,
# in which case the first text sent is its own opener (FirstTextConsent::OPENER: Brand, HELP,
# STOP, Msg frequency varies., Msg & data rates may apply.). Unconfirmed first
# texts fail loudly to both agent and owner; owner texts remain unchanged.
class Agent::FirstTextConsentTest < ActiveSupport::TestCase
  include AgentTestHelper
  include VoipmsTestHelper
  include ActiveJob::TestHelper

  setup do
    install_voipms_settings
    @maya = create_user(name: "Maya")
    @agent = @maya.agents.sole
    @agent.update!(phone_number: "+1 (647) 555-0123")
    @conversation = create_conversation(@agent)
    @forms = stub_voipms
  end

  teardown do
    remove_voipms_settings
  end

  private
    def as_ajent(&block)
      with_setting(:app, :name, "Acorn") { with_setting(:app, :url, "https://acn.test", &block) }
    end

  public

  test "(a) a number that texted in first is allowed without verbal consent and sends no confirmation" do
    texted_before(@agent, "4165550199")
    assert_equal "waiting", receive({ "to" => "4165550199", "body" => "On it." }, call_id: "c1")[:status]
    invocation = @conversation.invocations.find_by!(call_id: "c1")
    assert_not invocation.first_text_consent_needed?

    invocation.approve!(by: @maya)
    outcome = run_call("c1", "to" => "4165550199", "body" => "On it.")
    assert_equal "done", outcome[:status]
    assert_equal [ "On it." ], texts_in(@forms)
  end

  test "(b) owner-confirmed verbal consent sends the contact's opener first and skips it on the second text" do
    assert_equal "waiting", receive({ "to" => "2895550188", "body" => "Your parcel is here." }, call_id: "c1")[:status]
    invocation = @conversation.invocations.find_by!(call_id: "c1")
    assert invocation.first_text_consent_needed?

    invocation.approve!(by: @maya, verbal_consent: true)
    assert invocation.reload.approval.verbal_consent_at.present?

    outcome = run_call("c1", "to" => "2895550188", "body" => "Your parcel is here.")
    assert_equal "done", outcome[:status], outcome.inspect
    sent = texts_in(@forms)
    assert_equal 2, sent.size
    confirmation, body = sent
    assert_equal "#{DurableAssistants.config(:app, :name)}: you'll get texts from Maya's assistant at #{URI(DurableAssistants.config(:app, :url).to_s).host}. " \
      "Msg frequency varies. Msg & data rates may apply. Reply HELP for help, STOP to opt out.", confirmation, "her own opener, not the customer's welcome"
    assert DurableAssistants::Voipms.sms?(confirmation), "Maya's opener fits one GSM-7 SMS, so it goes on its own: #{confirmation.inspect}"
    assert_equal DurableAssistants::Voipms.plain(confirmation), confirmation, "confirmation must be plain GSM-7: #{confirmation.inspect}"
    assert_includes confirmation, DurableAssistants.config(:app, :name)
    assert_includes confirmation, "Msg frequency varies."
    assert_includes confirmation, "Msg & data rates may apply."
    assert_includes confirmation, "HELP"
    assert_includes confirmation, "STOP"
    assert_equal "Your parcel is here.", body

    # Second text to the same number no longer needs verbal consent or a second confirmation.
    receive({ "to" => "2895550188", "body" => "It is at the front door." }, call_id: "c2")
    second = @conversation.invocations.find_by!(call_id: "c2")
    assert_not second.first_text_consent_needed?
    second.approve!(by: @maya)
    run_call("c2", "to" => "2895550188", "body" => "It is at the front door.")
    assert_equal "It is at the front door.", texts_in(@forms).last
    assert_equal 3, @forms.size
  end

  test "(c) unconfirmed first outbound text is refused loudly to both owner and agent across approval, SMS YES, tool call, and Agent#text" do
    assert_equal "waiting", receive({ "to" => "2895550188", "body" => "Hello there." }, call_id: "c1")[:status]
    invocation = @conversation.invocations.find_by!(call_id: "c1")

    # Owner cannot approve without explicit verbal consent (loud refusal to owner).
    error = assert_raises(Invocation::ConsentRequired) { invocation.approve!(by: @maya) }
    assert_equal Agent::FirstTextConsent::APPROVAL_ERROR, error.message
    assert invocation.reload.awaiting_person?
    assert_empty @forms

    # Bare SMS YES cannot bypass verbal consent either (structural refusal via ConsentRequired < Conflict).
    @maya.update!(when_missed: "text")
    ApprovalPhone.create!(user: @maya, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
    approval_text = ApprovalText.create!(invocation: invocation, user: @maya, agent: @agent, code: "1234",
      version: Invocation::Card.new(invocation).version, expires_at: 30.minutes.from_now)
    assert_equal "expired", approval_text.answer("YES 1234", id: "501")
    assert invocation.reload.awaiting_person?
    assert_empty @forms

    # Even if an approval row existed without verbal_consent_at, Tool::SendText refuses loudly to the agent.
    invocation.create_approval!(decision: "approve", decided_by: @maya)
    invocation.update!(state: :approved)
    outcome = run_call("c1", "to" => "2895550188", "body" => "Hello there.")
    assert outcome[:isError]
    assert_includes outcome[:result][:error], "verbal consent"
    assert_equal "failed", invocation.reload.state
    assert_empty @forms

    # Structural gate in Agent#text also refuses directly.
    assert_raises(Agent::TextsNotAgreed) { @agent.text(to: "2895550188", body: "Bypass attempt") }
    assert_empty @forms
  end

  # The first text to someone new says whose assistant it is: the customer by name, else their
  # business, else the agent by its own name. Never "your", which is the customer's own welcome (Agent::Welcome::OPT_IN),
  # and never an email address.
  test "the first text to someone new names the customer: 'Maya's assistant'" do
    assert_equal "Acorn: you'll get texts from Maya's assistant at acn.test. Msg frequency varies. " \
      "Msg & data rates may apply. Reply HELP for help, STOP to opt out.", as_ajent { Agent::FirstTextConsent.confirmation_text(@agent) }
  end

  test "with no customer name, the first text names the business she gave" do
    @maya.update_columns(name: "")
    @agent.update!(intake: { "business_name" => "Harbour Bakery" })

    assert_equal "Acorn: you'll get texts from Harbour Bakery's assistant at acn.test. Msg frequency varies. " \
      "Msg & data rates may apply. Reply HELP for help, STOP to opt out.", as_ajent { Agent::FirstTextConsent.confirmation_text(@agent) }
  end

  test "with neither a customer name nor a business, the first text names the agent itself" do
    @maya.update_columns(name: "")
    @agent.update!(name: "Robin")

    assert_equal "Acorn: you'll get texts from Robin, an assistant at acn.test. Msg frequency varies. " \
      "Msg & data rates may apply. Reply HELP for help, STOP to opt out.", as_ajent { Agent::FirstTextConsent.confirmation_text(@agent) }
  end

  test "a customer name that is an email address is no name: neither the address nor its first part is said" do
    @maya.update_columns(name: "maya.lee@example.com", email: "maya.lee@example.com")
    @agent.update!(name: "Robin")
    assert_not @maya.reload.named?

    text = as_ajent { Agent::FirstTextConsent.confirmation_text(@agent) }
    assert_includes text, "from Robin, an assistant at acn.test."
    assert_no_match(/maya|example\.com|@/i, text)
  end

  test "the first text to someone new never says 'your assistant', whichever name it gives" do
    @agent.update!(name: "Robin", intake: { "business_name" => "Harbour Bakery" })
    texts = [ as_ajent { Agent::FirstTextConsent.confirmation_text(@agent) } ]
    @maya.update_columns(name: "")
    texts << as_ajent { Agent::FirstTextConsent.confirmation_text(@agent.reload) }
    @agent.update!(intake: nil)
    texts << as_ajent { Agent::FirstTextConsent.confirmation_text(@agent.reload) }

    assert_equal 3, texts.uniq.size, texts.inspect
    texts.each { assert_no_match(/\byour\b/i, it) }
  end

  # An opener past one SMS goes as an MMS, which may reach the phone after her words
  # sent as an SMS behind it. So then both go as one text: the opener, a blank line, her words. Its words are unchanged.
  { "a long customer name" => "Maria Fernanda Gonzalez", "a customer name past GSM-7" => "Zoë" }.each do |why, name|
    test "with #{why}, the opener and her words go as one text, the opener first" do
      @maya.update_columns(name: name)
      opener = Agent::FirstTextConsent.confirmation_text(@agent)
      assert_includes opener, "from #{name}'s assistant at "
      assert_not DurableAssistants::Voipms.sms?(opener), opener

      receive({ "to" => "2895550188", "body" => "Your parcel is here." }, call_id: "c1")
      @conversation.invocations.find_by!(call_id: "c1").approve!(by: @maya, verbal_consent: true)
      assert_equal "done", run_call("c1", "to" => "2895550188", "body" => "Your parcel is here.")[:status]

      assert_equal [ DurableAssistants::Voipms.plain("#{opener}\n\nYour parcel is here.") ], texts_in(@forms)
      assert_equal %w[ sendMMS ], @forms.map { it["method"] }.grep(/\Asend/)
    end
  end

  test "STOP still overrides verbal consent" do
    @agent.stop_texts("2895550188")
    outcome = run_call("c-stop", "to" => "2895550188", "body" => "Hello")
    assert outcome[:isError]
    assert_match "2895550188 texted STOP", outcome[:result][:error]
    assert_empty @forms
  end

  test "(d) owner texts remain unchanged: confirmed ApprovalPhone sends unasked, code goes with because :code, unticked stays blocked" do
    phone = ApprovalPhone.create!(user: @maya, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
    outcome = run_call("owner1", "to" => "6045550199", "body" => "Quick update.")
    assert_equal "done", outcome[:status]
    assert_equal [ "Quick update." ], texts_in(@forms)

    # Verification code still goes via because: :code even on an unconfirmed/unticked phone.
    phone.update!(confirmed_at: nil, texts_agreed_at: nil)
    assert @agent.text(to: "6045550199", body: "Your code is 123456.", because: :code).present?
    assert_equal "Your code is 123456.", texts_in(@forms).last

    # Unticked confirmed ApprovalPhone still refuses agent-initiated texts.
    phone.update!(confirmed_at: Time.current, texts_agreed_at: nil)
    refused = run_call("owner2", "to" => "6045550199", "body" => "Unsolicited.")
    assert refused[:isError]
    assert_equal 2, @forms.size
  end

  test "(e) a confirmed cell two members share is their own, not a stranger's: it needs no first-text consent" do
    sam = create_user(name: "Sam").tap { @agent.workspace.memberships.create!(user: it, role: "member") }
    [ @maya, sam ].each { ApprovalPhone.create!(user: it, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current) }

    assert_not Agent::FirstTextConsent.needed_for?(@agent, "6045550199")
    @agent.text(to: "6045550199", body: "Your card is waiting.")
    assert_equal [ "Your card is waiting." ], texts_in(@forms)

    # A cell a member gave but never confirmed is no proof it is theirs: it still needs consent.
    kim = create_user(name: "Kim").tap { @agent.workspace.memberships.create!(user: it, role: "member") }
    ApprovalPhone.create!(user: kim, agent: @agent, number: "2895550188", code: "123456", code_sent_at: Time.current)
    assert Agent::FirstTextConsent.needed_for?(@agent, "2895550188")
  end

  test "(f) checking a number never writes it to the log, for a member's confirmed cell or a stranger" do
    ApprovalPhone.create!(user: @maya, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output).tap { it.level = :debug }
    previous = [ Rails.logger, ActiveRecord::Base.logger ]
    Rails.logger = ActiveRecord::Base.logger = logger

    assert_not Agent::FirstTextConsent.needed_for?(@agent, "6045550199")
    assert Agent::FirstTextConsent.needed_for?(@agent, "2895550188")

    assert_match "SELECT", output.string, "the lookups were logged at all"
    [ "6045550199", "2895550188" ].each { assert_not_includes output.string, it }
  ensure
    Rails.logger, ActiveRecord::Base.logger = previous if previous
  end

  private
    def receive(arguments, call_id:)
      payload = invocation_payload(@conversation, tool: "send_text", arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: "send_text",
        arguments: arguments, digest: payload[:digest])
    end

    def run_call(call_id, arguments)
      receive(arguments, call_id: call_id)
      perform_enqueued_jobs(only: InvocationCallJob)
      receive(arguments, call_id: call_id)
    end

    def texts_in(forms) = forms.map { it["message"] }
end
