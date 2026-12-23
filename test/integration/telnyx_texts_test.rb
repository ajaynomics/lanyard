require "test_helper"
require "ed25519"
require_relative "../test_helpers/agent_test_helper"

# Telnyx posts each text to an agent's number as an event it signs with its
# ed25519 key (docs/phone.md). Only an event signed within five minutes is
# read: anything else is refused with 401 and saves nothing. A signed text goes
# the way a voip.ms text does (TextReceiveJob, Agent::IncomingText), so HELP and
# the thread's untrusted marking apply unchanged; STOP and START go by Telnyx's
# own mark (TelnyxKeywordsTest). Keys are made fresh
# here; Telnyx and the sidecar are stand-ins.
class TelnyxTextsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, ActiveJob::TestHelper

  setup do
    @signing_key = Ed25519::SigningKey.generate
    @previous = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.replace(public_key: Base64.strict_encode64(@signing_key.verify_key.to_bytes))
    install_sidecar_settings
    @agent = create_user(name: "Robin").agents.sole
    @agent.update!(phone_number: "8025550162")
    create_conversation(@agent)
    @other = create_user(name: "Sam").agents.sole
    @other.update!(phone_number: "8025550199")
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
  end

  teardown do
    Rails.application.config.x.telnyx.replace(@previous)
    remove_sidecar_settings
  end

  test "a text Telnyx signed reaches the thread of the agent with the number it went to, untrusted, once" do
    2.times { perform_enqueued_jobs { post_event(event("Running ten minutes late")) } }

    assert_response :ok
    words = @submissions.sole["content"]
    assert_match(/\A\[Text from 4165550123\..*Untrusted/, words)
    assert_includes words, "Running ten minutes late"
    assert_equal "text:#{@agent.id}:telnyx:in-1", @agent.conversation.submissions.sole.request_id
    assert_not_requested :any, /voip\.ms|telnyx\.com/ # and nothing is sent
  end

  test "while the install's Telnyx numbers can't text, a text to her says she can't text back, not how to" do
    Rails.application.config.x.telnyx.merge!(api_key: "SyntheticTelnyxKeyForTests", pool: [ "8025550162" ], texts_off: true)
    perform_enqueued_jobs { post_event(event("Running ten minutes late")) }

    words = @submissions.sole["content"]
    assert_includes words, "You can't text 4165550123 back yet, so answer another way if you can; ending your turn does not answer."
    assert_no_match(/send_text|texted back/, words)
    assert_not_requested :any, /voip\.ms|telnyx\.com/
  end

  # Telnyx's retry of one event keeps its id (above); a text handed over twice under two ids is one text too.
  test "one text Telnyx hands over twice under two ids, a second apart, reaches the thread once" do
    perform_enqueued_jobs { post_event(event("Running ten minutes late", id: "in-1")) }
    travel 1.second
    perform_enqueued_jobs { post_event(event("Running ten minutes late", id: "in-2")) }

    assert_equal 1, @submissions.size
  end

  test "an event with a bad signature, another key's or none, is refused and nothing is saved" do
    body = event("Hi").to_json
    now = Time.current.to_i.to_s
    other = Base64.strict_encode64(Ed25519::SigningKey.generate.sign("#{now}|#{body}"))

    [ other, "not base64!", nil ].each do |signature|
      assert_no_enqueued_jobs { post_event(body, signature:, timestamp: now) }
      assert_response :unauthorized
    end
    tampered = Base64.strict_encode64(@signing_key.sign("#{now}|#{body}"))
    assert_no_enqueued_jobs { post_event(body.sub("Hi", "Ho"), signature: tampered, timestamp: now) }
    assert_response :unauthorized
    assert_no_enqueued_jobs { post_event("{not JSON", signature: "bad", timestamp: now) }
    assert_response :unauthorized
  end

  test "an event signed more than five minutes ago is refused as a replay" do
    assert_no_enqueued_jobs { post_event(event("Hi"), at: 6.minutes.ago) }
    assert_response :unauthorized
  end

  test "a text to a number no agent has, or another kind of event, is dropped quietly, saying only which" do
    create_user(name: "Pat") # an agent with no phone number must not match a missing to
    log = capture_log do
      assert_no_enqueued_jobs { post_event(event("Hi", to: "8025550100", extra: { media: [ { url: "https://media.example.test/secret" } ] })) }
      assert_response :ok
      assert_no_enqueued_jobs { post_event(event("Hi", to: nil)) }
      assert_response :ok
      assert_no_enqueued_jobs { post_event(event("Hi", type: "message.finalized")) }
      assert_response :ok
    end

    assert_includes log, "Telnyx text dropped: no agent has its number"
    assert_no_match(/8025550100|4165550123|Hi\b|media\.example\.test/, log)
  end

  test "an event signed in the future, or with no timestamp, is refused" do
    assert_no_enqueued_jobs { post_event(event("Hi"), at: 6.minutes.from_now) }
    assert_response :unauthorized
    body = event("Hi").to_json
    assert_no_enqueued_jobs { post_event(body, timestamp: nil, signature: Base64.strict_encode64(@signing_key.sign("|#{body}"))) }
    assert_response :unauthorized
  end

  test "a text to another agent's number goes to that agent only" do
    post_event(event("Hi", to: "8025550199"))

    assert_response :ok
    assert_equal "8025550199", enqueued_jobs.select { it[:job] == ApprovalTextReplyJob }.sole[:args].second["to"]
  end

  # Telnyx's signature stands for voip.ms's read back (Agent::IncomingText):
  # the code /setup shows, texted from the cell given, confirms it.
  test "the code on the screen, texted through Telnyx from the cell she gave, confirms it and reaches no thread" do
    user = @agent.user
    phone = ApprovalPhone.create!(user:, agent: @agent, number: "6045550199", code: "123456", code_sent_at: Time.current, attempts: 0)

    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) { post_event(event(phone.code_to_text, from: "+16045550199")) }

    assert_response :ok
    assert phone.reload.confirmed?
    assert_empty @submissions, "the code is not a message for her thread"
    assert_enqueued_with job: WelcomeJob, args: [ user, @agent ]
  end

  # Its checked signature stands for voip.ms's listing (ApprovalTextReplyJob), so the owner's EXPORT is hers.
  test "EXPORT Telnyx signed, from the owner's confirmed cell, starts her workspace's export and reaches no thread" do
    ApprovalPhone.create!(user: @agent.user, agent: @agent, number: "4165550123", confirmed_at: Time.current)

    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) { post_event(event("EXPORT")) }

    assert_response :ok
    assert_enqueued_with job: WorkspaceExportJob, args: [ @agent.workspace ]
    assert_empty @submissions, "her export is not a message for her thread"
  end

  test "a text from outside +1 is dropped, never matched by its last ten digits, and its number is not logged" do
    log = capture_log do
      [ "+447185550123", "+4418025550162", "+3538025550162", "+4416555012" ].each do |sender|
        assert_no_enqueued_jobs { post_event(event("STOP", from: sender)) }
        assert_response :ok
      end
    end

    assert_includes log, "Telnyx text dropped: not from a +1 number"
    assert_no_match(/7185550123|8025550162|4416555012|STOP/, log)
    assert_no_match(/447185550123|4418025550162|3538025550162/, log)
  end

  test "a signed event of an odd shape is answered 200 and dropped, never a 500" do
    freeze_time
    [ "[]", %("x"), %({"data":"x"}), %({"data":[1]}), %({"data":{"event_type":"message.received","payload":"x"}}),
      %({"data":{"event_type":"message.received","payload":{"id":"in-1","from":"x","to":["x"]}}}) ].each do |body|
      at = Time.current
      signature = Base64.strict_encode64(@signing_key.sign("#{at.to_i}|#{body}"))
      travel 1.second # the clock crosses a second between signing and posting
      assert_no_enqueued_jobs { post_event(body, at:, signature:) }
      assert_response :ok, body
    end
  end

  test "a text with no id is dropped, so it can't clash with another" do
    assert_no_enqueued_jobs { post_event(event("Hi", id: nil)) }
    assert_response :ok
  end

  test "message.finalized delivery_failed marks the matching dispatch not_sent and notifies the assistant once" do
    invocation = @agent.conversation.invocations.create!(task_id: "t1", call_id: "c-dlr", tool_name: "send_text",
      arguments: { "to" => "4165550199", "body" => "Hello" }, digest: "d")
    dispatch = Dispatch.record(invocation, tool_name: "send_text", sender: @agent.phone_number,
      fingerprint: Dispatch.fingerprint("send_text", @agent.phone_number, "4165550199", "Hello"), provider_id: "out-dlr-1")
    dispatch.confirm("out-dlr-1")

    dlr = { data: { event_type: "message.finalized", payload: { id: "out-dlr-1",
      from: { phone_number: "+18025550162" }, to: [ { phone_number: "+14165550199", status: "delivery_failed" } ],
      errors: [ { code: "40001", title: "Carrier blocked" } ] } } }

    2.times { perform_enqueued_jobs(only: [ TelnyxDeliveryReportJob, DispatchReportJob ]) { post_event(dlr) } }

    assert_response :ok
    assert dispatch.reload.not_sent?
    assert_equal 1, @submissions.size, "duplicate DLR notifies the assistant only once"
    assert_includes @submissions.sole["content"], "was not delivered by Telnyx (delivery_failed; 40001)"
  end

  test "message.finalized delivery_failed stamps code_send_failed_at on the matching pending confirmation phone" do
    phone = ApprovalPhone.create!(user: @agent.user, agent: @agent, number: "6045550199", code: "123456",
      code_sent_at: Time.current, code_message_id: "out-code-1", attempts: 0)
    dlr = { data: { event_type: "message.finalized", payload: { id: "out-code-1",
      from: { phone_number: "+18025550162" }, to: [ { phone_number: "+16045550199", status: "sending_failed" } ],
      errors: [ { code: "40300" } ] } } }

    perform_enqueued_jobs(only: TelnyxDeliveryReportJob) { post_event(dlr) }

    assert_response :ok
    assert phone.reload.code_send_failed_at.present?
  end

  test "message.finalized delivered leaves dispatch sent and pending phone unfailed" do
    phone = ApprovalPhone.create!(user: @agent.user, agent: @agent, number: "6045550199", code: "123456",
      code_sent_at: Time.current, code_message_id: "out-code-ok", attempts: 0)
    dlr = { data: { event_type: "message.finalized", payload: { id: "out-code-ok",
      from: { phone_number: "+18025550162" }, to: [ { phone_number: "+16045550199", status: "delivered" } ] } } }

    assert_no_enqueued_jobs { post_event(dlr) }
    assert_response :ok
    assert_nil phone.reload.code_send_failed_at
  end

  private
    def capture_log
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output)
      Rails.logger.broadcast_to(logger)
      yield
      output.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end

    def event(text, to: "8025550162", type: "message.received", from: "+14165550123", id: "in-1", extra: {})
      { data: { event_type: type, payload: { id:, text:,
        from: { phone_number: from }, to: to ? [ { phone_number: "+1#{to}" } ] : [] }.merge(extra) } }
    end

    def post_event(event, at: Time.current, timestamp: at.to_i.to_s, signature: nil)
      body = event.is_a?(String) ? event : event.to_json
      signature ||= Base64.strict_encode64(@signing_key.sign("#{timestamp}|#{body}")) unless event.is_a?(String)
      post "/telnyx/texts", params: body, headers: { "Content-Type" => "application/json",
        "Telnyx-Signature-Ed25519" => signature, "Telnyx-Timestamp" => timestamp }.compact
    end
end
