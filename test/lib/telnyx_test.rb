require "test_helper"
require "ed25519"

# Inbound texts through Telnyx (docs/phone.md), beside voip.ms: reading events
# Telnyx signs with its ed25519 key. Keys are generated fresh here.
class TelnyxTest < ActiveSupport::TestCase
  setup do
    @signing_key = Ed25519::SigningKey.generate
    @previous = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.replace(public_key: Base64.strict_encode64(@signing_key.verify_key.to_bytes))
  end

  teardown { Rails.application.config.x.telnyx.replace(@previous) }

  test "an event signed by Telnyx's key, recently, is read; anything else is nil" do
    body = { data: { event_type: "message.received", payload: { id: "in-1", text: "Yes",
      from: { phone_number: "+14165550199" }, to: [ { phone_number: "+18025550162" } ] } } }.to_json
    now = Time.current.to_i.to_s
    signature = Base64.strict_encode64(@signing_key.sign("#{now}|#{body}"))

    event = DurableAssistants::Telnyx.verified_event(body, signature:, timestamp: now)
    assert_equal [ "message.received", "in-1", "4165550199", "8025550162", "Yes" ],
      [ event.type, event.id, event.from, event.to, event.text ]

    assert_nil DurableAssistants::Telnyx.verified_event(body.sub("Yes", "No!"), signature:, timestamp: now), "tampered body"
    old = 10.minutes.ago.to_i.to_s
    assert_nil DurableAssistants::Telnyx.verified_event(body, signature: Base64.strict_encode64(@signing_key.sign("#{old}|#{body}")), timestamp: old), "replayed"
    future = 10.minutes.from_now.to_i.to_s
    assert_nil DurableAssistants::Telnyx.verified_event(body, signature: Base64.strict_encode64(@signing_key.sign("#{future}|#{body}")), timestamp: future), "future"
    assert_nil DurableAssistants::Telnyx.verified_event(body, signature: "not base64!", timestamp: now)
    assert_nil DurableAssistants::Telnyx.verified_event(body, signature:, timestamp: "not-a-time")
    assert_nil DurableAssistants::Telnyx.verified_event(body, signature: nil, timestamp: nil)
    assert_nil DurableAssistants::Telnyx.verified_event(body, signature: nil, timestamp: now), "no signature, fresh timestamp"
    assert_nil DurableAssistants::Telnyx.verified_event("not json", signature: Base64.strict_encode64(@signing_key.sign("#{now}|not json")), timestamp: now), "signed, but not JSON"

    { "+447185550123" => nil, "+4412025550123" => nil, "+3538025550162" => nil, "+4416555012" => nil, "+1 (416) 555-0199" => "4165550199", "14165550199" => "4165550199" }.each do |sender, from|
      foreign = body.sub("+14165550199", sender)
      read = DurableAssistants::Telnyx.verified_event(foreign, signature: Base64.strict_encode64(@signing_key.sign("#{now}|#{foreign}")), timestamp: now)
      from ? assert_equal(from, read.from, sender) : assert_nil(read.from, sender)
    end

    Rails.application.config.x.telnyx.replace(public_key: "")
    assert_nil DurableAssistants::Telnyx.verified_event(body, signature:, timestamp: now), "blank public key"
  end
end
