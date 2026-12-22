require "test_helper"

# Outbound texts through Telnyx (docs/phone.md), beside voip.ms: the same
# send_text as Voipms's, so an agent's carrier can be either. Every request
# here is a WebMock stub at a fictional number; nothing reaches Telnyx.
class TelnyxSendTest < ActiveSupport::TestCase
  Telnyx = DurableAssistants::Telnyx
  Carrier = DurableAssistants::Carrier
  KEY = "SyntheticTelnyxKeyForTests"
  URL = "https://api.telnyx.com/v2/messages"

  setup do
    @previous = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.replace(api_key: KEY)
    # The waits between parts, kept rather than slept (as VoipmsTestHelper does).
    gaps = @gaps = []
    @pause = Telnyx.method(:pause)
    Telnyx.define_singleton_method(:pause) { gaps << it }
  end

  teardown do
    Telnyx.define_singleton_method(:pause, @pause)
    Telnyx.private_class_method :pause
    Rails.application.config.x.telnyx.replace(@previous)
  end

  test "a test can't reach Telnyx: an unstubbed send is refused before it leaves" do
    assert_raises(WebMock::NetConnectNotAllowedError) { send_text("Hello") }
  end

  test "a text goes as JSON with the key in its header alone, the numbers in E.164, and Telnyx's id comes back" do
    sent = stub_request(:post, URL)
      .with(headers: { "Authorization" => "Bearer #{KEY}", "Content-Type" => "application/json" },
        body: { from: "+18025550162", to: "+14165550199", text: "Hello" }.to_json)
      .to_return(status: 200, body: { data: { id: "out-1" } }.to_json)

    assert_equal "out-1", send_text("Hello")
    assert_requested sent, times: 1
    assert Telnyx.configured?
    Rails.application.config.x.telnyx.replace(api_key: "")
    assert_not Telnyx.configured?
  end

  test "parts go PART_GAP apart; a later part refused says how many went" do
    stub_request(:post, URL).to_return({ status: 200, body: { data: { id: "out-1" } }.to_json },
      { status: 400, body: { errors: [ { code: "40310", detail: "Invalid 'to' address" } ] }.to_json })

    error = assert_raises(Carrier::Error) { send_text([ "One", "Two" ]) }
    assert_equal [ :refused, "40310", 400, 1 ], [ error.reason, error.status, error.http_code, error.sent_parts ]
    assert_equal [ Telnyx::PART_GAP ], @gaps
  end

  test "a refusal is tried again up to `tries`, PART_GAP apart, and once by default" do
    stub_request(:post, URL).to_return({ status: 429, body: { errors: [ { code: "10011" } ] }.to_json },
      { status: 200, body: { data: { id: "out-2" } }.to_json })
    assert_equal "out-2", send_text("Hi", tries: 2)
    assert_equal [ Telnyx::PART_GAP ], @gaps

    stub_request(:post, URL).to_return(status: 429, body: { errors: [ { code: "10011" } ] }.to_json)
    assert_raises(Carrier::Error) { send_text("Hi") }
    assert_requested :post, URL, times: 3
  end

  test "nothing is sent past 1,600 characters a text, or without a key" do
    stub_request(:post, URL)
    error = assert_raises(Carrier::Error) { send_text([ "Fine", "x" * 1601 ]) }
    assert_equal :too_long, error.reason
    assert_equal "x" * 1600, "x" * Telnyx::TEXT_LIMIT

    Rails.application.config.x.telnyx.replace(api_key: nil)
    assert_equal :credentials_missing, assert_raises(Carrier::Error) { send_text("Hi") }.reason
    assert_not_requested :post, URL
  end

  test "a refusal that echoes the key never names it" do
    stub_request(:post, URL).to_return(status: 401, body: { errors: [ { code: KEY } ] }.to_json)
    error = assert_raises(Carrier::Error) { send_text("Hi") }
    assert_equal Carrier::Error::UNKNOWN_STATUS, error.status
    assert_not_includes error.message, KEY

    [ KEY.first(12), "#{KEY}_1", nil ].each do |code|
      stub_request(:post, URL).to_return(status: 401, body: { errors: [ { code: } ] }.to_json)
      assert_equal Carrier::Error::UNKNOWN_STATUS, assert_raises(Carrier::Error) { send_text("Hi") }.status, code.inspect
    end
  end

  test "a server error fails; a connection never opened was not sent" do
    stub_request(:post, URL).to_return(status: 503, body: "")
    assert_equal [ :server_error, 503 ], assert_raises(Carrier::Error) { send_text("Hi", tries: 2) }.then { [ it.reason, it.http_code ] }
    assert_requested :post, URL, times: 1

    stub_request(:post, URL).to_raise(Net::OpenTimeout)
    assert_equal :connect_timeout, assert_raises(Carrier::Error) { send_text("Hi") }.reason
  end

  test "an answer lost or unreadable leaves the text unconfirmed, never sent again" do
    { -> { it.to_raise(Net::ReadTimeout) } => "timed out waiting for a response", -> { it.to_raise(Net::WriteTimeout) } => "timed out sending the request",
      -> { it.to_raise(Errno::ECONNRESET) } => Carrier::Error::UNKNOWN_STATUS, -> { it.to_return(status: 200, body: "<html>") } => "unreadable response",
      -> { it.to_return(status: 400, body: "<html>") } => "HTTP 400", -> { it.to_return(status: 200, body: { data: {} }.to_json) } => "HTTP 200",
      -> { it.to_return(status: 200, body: { data: "out-1" }.to_json) } => "HTTP 200"
    }.each do |answer, said|
      WebMock.reset!
      answer.(stub_request(:post, URL))
      assert_match said, assert_raises(Carrier::Unconfirmed) { send_text("Hi", tries: 3) }.message
      assert_requested :post, URL, times: 1
    end
  end

  test "only a North American number is texted; any other sends nothing, never cut to its last ten digits" do
    stub_request(:post, "https://api.telnyx.com/v2/messages").to_return(status: 200, body: { data: { id: "msg-1" } }.to_json)
    assert_equal "msg-1", Telnyx.send_text(from: "+1 (802) 555-0162", to: "14165550199", body: "Hi")
    assert_requested :post, "https://api.telnyx.com/v2/messages", times: 1,
      body: { from: "+18025550162", to: "+14165550199", text: "Hi" }.to_json
    [ "+442079460958", "4165550", "", nil ].each do |to|
      error = assert_raises(Carrier::Error, to.inspect) { Telnyx.send_text(from: "8025550162", to:, body: "Hi") }
      assert_equal :validation, error.reason, to.inspect
      assert_not error.outcome_unknown?, to.inspect
    end
    assert_requested :post, "https://api.telnyx.com/v2/messages", times: 1
  end

  test "a sent text is looked up at Telnyx by its id: found, not found, or not known" do
    found = stub_request(:get, "#{URL}/out-1").with(headers: { "Authorization" => "Bearer #{KEY}" })
      .to_return(status: 200, body: { data: { id: "out-1", to: [ { status: "sent" } ] } }.to_json)
    assert_equal "out-1", sent_id("out-1")
    assert_requested found, times: 1

    stub_request(:get, "#{URL}/out-2").to_return(status: 404, body: { errors: [ { code: "10005" } ] }.to_json)
    assert_nil sent_id("out-2")

    { 503 => :server_error, 401 => :refused, 403 => :refused }.each do |code, reason|
      stub_request(:get, "#{URL}/out-3").to_return(status: code, body: { errors: [ { code: "10009" } ] }.to_json)
      assert_equal reason, assert_raises(Carrier::Error, code.to_s) { sent_id("out-3") }.reason
    end
    stub_request(:get, "#{URL}/out-4").to_return(status: 200, body: "<html>")
    assert_equal :unreadable_response, assert_raises(Carrier::Error) { sent_id("out-4") }.reason
    stub_request(:get, "#{URL}/out-5").to_raise(Net::ReadTimeout)
    assert_raises(Carrier::Error) { sent_id("out-5") }
  end

  test "a text with no id, or an id that isn't Telnyx's shape, is never looked up: Telnyx can't find one by its words" do
    stub_request(:get, /api\.telnyx\.com/)
    [ nil, "", "../balance", "out-1?x=1" ].each do |id|
      error = assert_raises(Carrier::Error, id.inspect) { sent_id(id) }
      assert_equal :unaskable, error.reason, id.inspect
      assert_match(/Telnyx's message log/, error.message)
    end
    Rails.application.config.x.telnyx.replace(api_key: nil)
    assert_equal :credentials_missing, assert_raises(Carrier::Error) { sent_id("out-1") }.reason
    assert_not_requested :get, /api\.telnyx\.com/
  end

  test "the pool is the install's Telnyx numbers, ten digits; only they are Telnyx's" do
    with_setting(:telnyx, :pool, [ "+1 (647) 555-0123", "4165550199", "16475550123", "+447185550123", "555", "" ]) do
      assert_equal [ "6475550123", "4165550199" ], Telnyx.pool
      assert Telnyx.number?("6475550123")
      assert Telnyx.number?("+16475550123")
      assert Telnyx.number?("1 416 555 0199")
      assert_not Telnyx.number?("4165550101")
      assert_not Telnyx.number?("+447185550123")
      assert_not Telnyx.number?(nil)
      assert_not Telnyx.number?("")
    end
    [ [], nil ].each do |empty|
      with_setting(:telnyx, :pool, empty) do
        assert_equal [], Telnyx.pool
        assert_not Telnyx.number?("6475550123")
      end
    end
  end

  test "voip.ms's errors are carrier errors, so a rescue of either catches both" do
    assert_operator DurableAssistants::Voipms::Error, :<, Carrier::Error
    assert_operator DurableAssistants::Voipms::TimedOut, :<, Carrier::Error
    assert_operator DurableAssistants::Voipms::Unconfirmed, :<, Carrier::Unconfirmed
    error = DurableAssistants::Voipms::Error.new("x", reason: :refused, status: "sms_failed", http_code: 200)
    assert_equal "refused (HTTP 200; sms_failed)", error.diagnostic
    assert_equal DurableAssistants::Voipms::Error, error.after_sent(1).class
  end

  private
    def send_text(body, tries: 1) = Telnyx.send_text(from: "8025550162", to: "4165550199", body:, tries:)
    def sent_id(provider_id) = Telnyx.sent_id(from: "8025550162", to: "4165550199", body: "Hi", since: 1.hour.ago, provider_id:)
end
