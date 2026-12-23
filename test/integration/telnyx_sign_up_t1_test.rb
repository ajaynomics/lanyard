require "test_helper"
require "ed25519"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# End-to-end T1 flow:
# - With an unregistered Telnyx number (telnyx_numbers.registered_at is nil),
#   nothing is ever sent to Telnyx: new self-serve sign-ups take the Telnyx
#   number (never a voip.ms spare when TELNYX__ONLY=true), send zero codes,
#   leave "I've texted you a code" out of the welcome email, go straight past
#   the code step on /setup, and can chat and receive approvals by email/in-app.
# - Once telnyx_numbers.registered_at is stamped (telnyx:register), the code
#   step and confirmation code return automatically for new sign-ups with no
#   release, and message.finalized failures still mark code_send_failed_at.
# - Every outbound text from an unregistered Telnyx number (send_text, auto
#   replies, notices) is refused before any HTTP call, so the assistant never
#   claims a text was sent.
class TelnyxSignUpT1Test < ActionDispatch::IntegrationTest
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  EMAIL = "marco.example@example.test"
  TELNYX_NUMBER = "8025550162"
  VOIPMS_EXISTING = "4165550101"
  VOIPMS_SPARE = "4165550102"
  MESSAGES = "https://api.telnyx.com/v2/messages"

  setup do
    @signing_key = Ed25519::SigningKey.generate
    @previous_telnyx = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.replace(
      api_key: "SyntheticTelnyxKeyForTests",
      public_key: Base64.strict_encode64(@signing_key.verify_key.to_bytes),
      pool: [ TELNYX_NUMBER ],
      only: true
    )
    install_sidecar_settings
    install_email_settings
    install_voipms_settings
    @voipms_forms = stub_voipms
    @telnyx_sent = []
    stub_request(:post, MESSAGES).to_return do |request|
      @telnyx_sent << JSON.parse(request.body)
      { status: 200, body: { data: { id: "out-code-#{@telnyx_sent.size}" } }.to_json }
    end
  end

  teardown do
    Rails.application.config.x.telnyx.replace(@previous_telnyx)
    remove_voipms_settings
    remove_email_settings
    remove_sidecar_settings
  end

  test "a new person with an unregistered Telnyx number reaches /setup with zero texts sent to Telnyx" do
    existing = create_user(name: "Existing", email: "existing@example.test").agents.sole
    existing.update!(phone_number: VOIPMS_EXISTING)
    spare = PhoneNumberOrder.create!(number: VOIPMS_SPARE, state: "spare")
    telnyx_row = TelnyxNumber.create!(number: TELNYX_NUMBER, messaging_profile_id: "profile-1") # registered_at: nil

    with_setting(:app, :sign_up_card, true) do
      with_setting(:voipms, :pool, [ "4165550109" ]) do
        sign_in_via_ajent(ordinary: false, subject: "sub-marco-t1", email: EMAIL, name: "Marco Example")
        assert_equal edit_sign_up_path, path

        perform_enqueued_jobs(only: [ ApprovalPhoneCodeJob, MailDeliveryJob ]) do
          patch sign_up_path, params: { sign_up: { agent_name: "Robin", name: "Marco Example", email: EMAIL,
            username: "marco", number: "6045550199", texts: "1", emergency_notice: "1", terms: "1" } }
        end

        assert_redirected_to setup_path
        user = User.find_by!(oidc_sub: "sub-marco-t1") # tenancy-ok: test reads the person it signed in
        starter = user.starter
        assert_equal TELNYX_NUMBER, starter.reload.phone_number
        assert_equal DurableAssistants::Telnyx, starter.carrier
        assert_equal VOIPMS_EXISTING, existing.reload.phone_number
        assert_equal DurableAssistants::Voipms, existing.carrier
        assert spare.reload.spare?, "voip.ms DB spare is untouched when TELNYX__ONLY=true"
        assert_empty @voipms_forms, "nothing is sent through voip.ms"
        assert_empty @telnyx_sent, "zero texts sent to Telnyx before campaign registration"
        assert_not_requested :post, MESSAGES

        phone = user.reload.approval_phone
        assert phone.present? && !phone.confirmed?
        assert_nil phone.code
        assert_nil phone.code_sent_at

        # Welcome email goes without claiming a code was texted.
        welcome = ActionMailer::Base.deliveries.find { it.to.include?(EMAIL) }
        assert welcome, "welcome email goes without a confirmed cell"
        assert_not_includes welcome.body.decoded, "I’ve texted you a code"

        # /setup skips straight past the code step to the setup page (no code page, no new words).
        get "/setup"
        assert_response :success
        assert_select "h1", /\ASay hello to /
        assert_select "input[name='approval_phone[code]']", count: 0

        # Home has no stale code banner, and chat + email/in-app approvals work without a confirmed cell.
        get root_path
        assert_response :success
        assert_select ".home__step", count: 0

        stub_request(:post, "#{SIDECAR}/v1/conversations").to_return(status: 201, body: { id: 91 }.to_json)
        stub_request(:post, "#{SIDECAR}/v1/conversations/91/submissions").to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
        stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/91/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
        stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/91/wake}).to_return(status: 202, body: "{}")
        post conversation_submissions_path(starter.conversation), params: { content: "Hello Robin", request_id: SecureRandom.uuid }
        assert_redirected_to conversation_page_path(starter.conversation)
        assert_equal 1, starter.conversation.reload.submissions.count

        invocation = starter.conversation.invocations.create!(task_id: "t1", call_id: "c1", tool_name: "send_email",
          arguments: { "to" => [ "client@example.test" ], "subject" => "Hi", "body" => "Hello" }, digest: "d",
          state: "awaiting_person", expires_at: 1.hour.from_now)
        assert_enqueued_with(job: MailDeliveryJob) { starter.conversation.notify_needs_you(invocation) }
        assert_no_enqueued_jobs(only: ApprovalTextJob)

        # Before approval, Onboarding nudges skip :phone ("confirm your phone") while keeping :google.
        ActionMailer::Base.deliveries.clear
        travel_to(2.days.from_now.in_time_zone(starter.time_zone).change(hour: 12)) do
          perform_enqueued_jobs(only: MailDeliveryJob) { assert Agent::Onboarding.new(starter.reload).nudge! }
        end
        nudge = ActionMailer::Base.deliveries.find { it.to.include?(EMAIL) }
        assert nudge, "onboarding reminder for Google still goes by email"
        assert_includes nudge.body.decoded, "connect your Google account"
        assert_not_includes nudge.body.decoded, "confirm your phone"

        # Asking for a code in Settings before carrier approval sends nothing to Telnyx,
        # shows the existing failure alert, and never claims a code was texted.
        perform_enqueued_jobs(only: ApprovalPhoneCodeJob) do
          post settings_approval_phone_path, params: { approval_phone: { number: "6045550199" }, text_consent: "1" }
        end
        assert_redirected_to settings_account_path(anchor: "approval_phone")
        follow_redirect!
        assert_response :success
        assert_includes response.body, "We couldn’t text your code."
        assert_not_includes response.body, "texted to"
        assert_not_includes response.body, "We texted a code"
        assert_empty @telnyx_sent
        assert_not_requested :post, MESSAGES

        # Once registered_at is filled on approval day, nothing is auto-sent and neither /setup nor Home
        # suddenly springs a stale code prompt on someone who signed up without a code; they confirm in Settings.
        telnyx_row.update!(registered_at: Time.current)
        get "/setup"
        assert_response :success
        assert_select "h1", /\ASay hello to /
        get root_path
        assert_response :success
        assert_select ".home__step", count: 0
        assert_empty @telnyx_sent

        perform_enqueued_jobs(only: ApprovalPhoneCodeJob) do
          post settings_approval_phone_path, params: { approval_phone: { number: "6045550199" }, text_consent: "1" }
        end
        assert_equal 1, @telnyx_sent.size
        assert_equal "out-code-1", user.reload.approval_phone.code_message_id
      end
    end
  end

  test "same person with a registered Telnyx number gets the code page and confirmation code, and DLR failure marks it failed" do
    TelnyxNumber.create!(number: TELNYX_NUMBER, messaging_profile_id: "profile-1", registered_at: Time.current)

    with_setting(:app, :sign_up_card, true) do
      sign_in_via_ajent(ordinary: false, subject: "sub-marco-reg", email: EMAIL, name: "Marco Example")
      perform_enqueued_jobs(only: [ ApprovalPhoneCodeJob, MailDeliveryJob ]) do
        patch sign_up_path, params: { sign_up: { agent_name: "Robin", name: "Marco Example", email: EMAIL,
          username: "marco", number: "6045550199", texts: "1", emergency_notice: "1", terms: "1" } }
      end

      user = User.find_by!(oidc_sub: "sub-marco-reg") # tenancy-ok: test reads the person it signed in
      assert_equal 1, @telnyx_sent.size
      assert_equal "out-code-1", user.reload.approval_phone.code_message_id

      welcome = ActionMailer::Base.deliveries.find { it.to.include?(EMAIL) }
      assert_includes welcome.body.decoded, "I’ve texted you a code."

      get "/setup"
      assert_response :success
      assert_select "h1", "Robin just texted you a code."

      # Async delivery_failed DLR stamps code_send_failed_at, surfacing the existing failure copy.
      dlr = { data: { event_type: "message.finalized", payload: { id: "out-code-1",
        from: { phone_number: "+1#{TELNYX_NUMBER}" },
        to: [ { phone_number: "+16045550199", status: "delivery_failed" } ],
        errors: [ { code: "40001" } ] } } }
      perform_enqueued_jobs(only: TelnyxDeliveryReportJob) { post_telnyx(dlr) }
      assert_response :ok
      assert user.reload.approval_phone.code_send_failed_at.present?
    end
  end

  test "an assistant's outbound text before approval never leaves and the assistant is told it wasn't sent" do
    TelnyxNumber.create!(number: TELNYX_NUMBER, messaging_profile_id: "profile-1") # registered_at: nil
    user = create_user(name: "Maya", email: "maya@example.test")
    agent = user.agents.sole
    agent.update!(phone_number: TELNYX_NUMBER)
    conversation = create_conversation(agent)
    texted_before(agent, "4165550199")
    agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: user)

    payload = invocation_payload(conversation, tool: "send_text", arguments: { "to" => "4165550199", "body" => "On my way." }, call_id: "c-unreg")
    Invocation.receive(conversation, task_id: payload[:taskId], call_id: "c-unreg", tool: "send_text",
      arguments: { "to" => "4165550199", "body" => "On my way." }, digest: payload[:digest])
    perform_enqueued_jobs(only: InvocationCallJob)
    outcome = Invocation.receive(conversation, task_id: payload[:taskId], call_id: "c-unreg", tool: "send_text",
      arguments: { "to" => "4165550199", "body" => "On my way." }, digest: payload[:digest]).deep_symbolize_keys

    assert outcome[:isError], "assistant is refused, never told the text was sent"
    assert_match(/not sent|registration/i, outcome[:result][:error])
    assert_not_includes outcome[:result].keys, :sent
    assert_equal "not_sent", conversation.invocations.find_by!(call_id: "c-unreg").dispatch.state
    assert_empty @telnyx_sent
    assert_not_requested :post, MESSAGES

    # Inbound HELP and automatic answer-back also send nothing to Telnyx before approval.
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
    help = { data: { event_type: "message.received", payload: { id: "in-help", text: "HELP",
      from: { phone_number: "+14165550199" }, to: [ { phone_number: "+1#{TELNYX_NUMBER}" } ] } } }
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) { post_telnyx(help) }
    assert_empty @telnyx_sent
    assert_not_requested :post, MESSAGES
  end

  private
    def post_telnyx(payload)
      body = payload.to_json
      timestamp = Time.current.to_i.to_s
      signature = Base64.strict_encode64(@signing_key.sign("#{timestamp}|#{body}"))
      post "/telnyx/texts", params: body, headers: { "Content-Type" => "application/json",
        "Telnyx-Signature-Ed25519" => signature, "Telnyx-Timestamp" => timestamp }
    end
end
