require "test_helper"
require "ed25519"
require_relative "../test_helpers/agent_test_helper"

class TelnyxTexmlTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @signing_key = Ed25519::SigningKey.generate
    @previous_telnyx = Rails.application.config.x.telnyx.dup
    @previous_voice = Rails.application.config.x.voice.dup
    Rails.application.config.x.telnyx.replace(
      api_key: "SyntheticTelnyxApiKeyForTests",
      public_key: Base64.strict_encode64(@signing_key.verify_key.to_bytes),
      texml_connection_id: "conn-test-123"
    )
    Rails.application.config.x.voice.replace(api_key: "SyntheticVoiceApiKeyForTests")
  end

  teardown do
    Rails.application.config.x.telnyx.replace(@previous_telnyx)
    Rails.application.config.x.voice.replace(@previous_voice)
  end

  test "verified_form accepts a real Ed25519 signature over the exact raw urlencoded body" do
    raw = "CallSid=call-1&CallSessionId=sess-1&From=%2B14165550123&To=%2B18025550162&Direction=inbound"
    timestamp = Time.current.to_i.to_s
    signature = Base64.strict_encode64(@signing_key.sign("#{timestamp}|#{raw}"))

    fields = DurableAssistants::Telnyx::Texml.verified_form(raw, signature:, timestamp:)

    assert_equal "call-1", fields["CallSid"]
    assert_equal "sess-1", fields["CallSessionId"]
    assert_equal "+14165550123", fields["From"]
    assert_equal "+18025550162", fields["To"]
  end

  test "verified_form rejects tampered body, wrong key, missing headers, stale or future timestamps, and blank public key" do
    raw = "CallSid=call-1&To=%2B18025550162"
    now = Time.current.to_i.to_s
    valid = Base64.strict_encode64(@signing_key.sign("#{now}|#{raw}"))
    other = Base64.strict_encode64(Ed25519::SigningKey.generate.sign("#{now}|#{raw}"))

    assert_nil DurableAssistants::Telnyx::Texml.verified_form("#{raw}&Extra=1", signature: valid, timestamp: now)
    assert_nil DurableAssistants::Telnyx::Texml.verified_form(raw, signature: other, timestamp: now)
    assert_nil DurableAssistants::Telnyx::Texml.verified_form(raw, signature: "not-base64!", timestamp: now)
    assert_nil DurableAssistants::Telnyx::Texml.verified_form(raw, signature: nil, timestamp: now)
    assert_nil DurableAssistants::Telnyx::Texml.verified_form(raw, signature: valid, timestamp: nil)
    assert_nil DurableAssistants::Telnyx::Texml.verified_form(raw, signature: valid, timestamp: "not-a-number")

    stale = 6.minutes.ago.to_i.to_s
    stale_sig = Base64.strict_encode64(@signing_key.sign("#{stale}|#{raw}"))
    assert_nil DurableAssistants::Telnyx::Texml.verified_form(raw, signature: stale_sig, timestamp: stale)

    future = 6.minutes.from_now.to_i.to_s
    future_sig = Base64.strict_encode64(@signing_key.sign("#{future}|#{raw}"))
    assert_nil DurableAssistants::Telnyx::Texml.verified_form(raw, signature: future_sig, timestamp: future)

    with_setting(:telnyx, :public_key, "") do
      assert_nil DurableAssistants::Telnyx::Texml.verified_form(raw, signature: valid, timestamp: now)
    end
  end

  test "record_xml escapes greeting and URLs and sets 180s maxLength and hangup action" do
    xml = DurableAssistants::Telnyx::Texml.record_xml(
      greeting: %(Hi & welcome to <"Jane's"> line.),
      action_url: "https://assistants.example.test/telnyx/calls/hangup",
      status_callback_url: "https://assistants.example.test/telnyx/recordings"
    )

    assert_includes xml, '<?xml version="1.0" encoding="UTF-8"?>'
    assert_includes xml, "<Say>Hi &amp; welcome to &lt;&quot;Jane&#39;s&quot;&gt; line.</Say>"
    assert_includes xml, 'action="https://assistants.example.test/telnyx/calls/hangup"'
    assert_includes xml, 'recordingStatusCallback="https://assistants.example.test/telnyx/recordings"'
    assert_includes xml, 'recordingStatusCallbackEvent="completed absent"'
    assert_includes xml, 'maxLength="180"'
    assert_includes xml, 'channels="single"'
    assert_includes xml, 'playBeep="true"'
    assert_includes xml, "<Hangup/>"
  end

  test "hangup_xml returns a clean Hangup TeXML response" do
    xml = DurableAssistants::Telnyx::Texml.hangup_xml

    assert_includes xml, '<?xml version="1.0" encoding="UTF-8"?>'
    assert_includes xml, "<Response>"
    assert_includes xml, "<Hangup/>"
    assert_not_includes xml, "<Record"
  end

  test "greeting_for uses exact default wording and supports assistant and owner interpolation" do
    agent = create_user(name: "Robin Hood").agents.sole
    agent.update!(name: "Jane")

    assert_equal "Please leave a message after the tone.", DurableAssistants::Telnyx::Texml.greeting_for(agent)
    assert_equal "Hi, this is Jane for Robin.",
      DurableAssistants::Telnyx::Texml.greeting_for(agent, template: "Hi, this is %{assistant} for %{owner}.")
  end

  test "download_audio enforces HTTPS, S3/Telnyx host allowlist, max byte size, non-empty body, and never leaks URL" do
    disallowed = [
      "http://bucket.s3.amazonaws.com/recording.mp3",
      "https://169.254.169.254/latest/meta-data/secret",
      "https://evil.example.test/secret-token-xyz.mp3",
      "https://s3.amazonaws.com.evil.example.test/secret-token-xyz.mp3",
      "https://user:pass@bucket.s3.amazonaws.com/secret.mp3"
    ]
    disallowed.each do |url|
      error = assert_raises(DurableAssistants::Telnyx::Texml::Error) do
        DurableAssistants::Telnyx::Texml.download_audio(url) { |_file| flunk "should not yield" }
      end
      assert_not_includes error.message, "secret"
      assert_not_includes error.message, url
    end
    assert_not_requested :any, /.*/

    signed = "https://telnyx-recordings.s3.us-east-1.amazonaws.com/rec-1.mp3?X-Amz-Signature=supersecreturltoken"
    stub_request(:get, signed).to_return(status: 200, body: "ID3fake-mp3-bytes")
    bytes = DurableAssistants::Telnyx::Texml.download_audio(signed, &:read)
    assert_equal "ID3fake-mp3-bytes", bytes

    stub_request(:get, signed).to_return(status: 200, body: "")
    empty_error = assert_raises(DurableAssistants::Telnyx::Texml::Error) do
      DurableAssistants::Telnyx::Texml.download_audio(signed) { |_file| flunk "empty should fail" }
    end
    assert_not_includes empty_error.message, "supersecreturltoken"

    stub_request(:get, signed).to_return(status: 200, body: "a" * 128)
    size_error = assert_raises(DurableAssistants::Telnyx::Texml::Error) do
      DurableAssistants::Telnyx::Texml.download_audio(signed, max_bytes: 64) { |_file| flunk "oversized should fail" }
    end
    assert_not_includes size_error.message, "supersecreturltoken"
  end

  test "list_recordings paginates through meta.total_pages with connection_id filter" do
    stub_request(:get, "https://api.telnyx.com/v2/recordings")
      .with(query: { "filter[connection_id]" => "conn-test-123", "page[size]" => "50", "page[number]" => "1" },
        headers: { "Authorization" => "Bearer SyntheticTelnyxApiKeyForTests" })
      .to_return(status: 200, body: { data: [ { id: "rec-1" } ], meta: { total_pages: 2, page_number: 1 } }.to_json)
    stub_request(:get, "https://api.telnyx.com/v2/recordings")
      .with(query: { "filter[connection_id]" => "conn-test-123", "page[size]" => "50", "page[number]" => "2" },
        headers: { "Authorization" => "Bearer SyntheticTelnyxApiKeyForTests" })
      .to_return(status: 200, body: { data: [ { id: "rec-2" } ], meta: { total_pages: 2, page_number: 2 } }.to_json)

    items = DurableAssistants::Telnyx::Texml.list_recordings

    assert_equal %w[ rec-1 rec-2 ], items.map { it["id"] }
  end

  test "transcriber defaults to gpt-transcribe, respects VOICE__TRANSCRIPTION_MODEL, and returns nil when unconfigured" do
    assert_equal "gpt-transcribe", DurableAssistants::Telnyx::Transcriber.model

    bodies = []
    stub_request(:post, "https://api.openai.com/v1/audio/transcriptions")
      .with(headers: { "Authorization" => "Bearer SyntheticVoiceApiKeyForTests" })
      .to_return do |request|
        bodies << request.body
        { status: 200, body: { text: "Please call me back after three." }.to_json }
      end

    transcript = DurableAssistants::Telnyx::Transcriber.transcribe(StringIO.new("ID3mp3"), filename: "voicemail.mp3")
    assert_equal "Please call me back after three.", transcript
    assert_includes bodies.last, "name=\"model\"\r\n\r\ngpt-transcribe\r\n"

    with_setting(:voice, :transcription_model, "gpt-transcribe-custom") do
      assert_equal "gpt-transcribe-custom", DurableAssistants::Telnyx::Transcriber.model
      DurableAssistants::Telnyx::Transcriber.transcribe(StringIO.new("ID3mp3"), filename: "voicemail.mp3")
      assert_includes bodies.last, "name=\"model\"\r\n\r\ngpt-transcribe-custom\r\n"
    end

    with_setting(:voice, :api_key, nil) do
      assert_nil DurableAssistants::Telnyx::Transcriber.transcribe(StringIO.new("ID3mp3"), filename: "voicemail.mp3")
    end
    assert_requested :post, "https://api.openai.com/v1/audio/transcriptions", times: 2
  end
end
