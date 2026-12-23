require "test_helper"
require "ed25519"
require_relative "../test_helpers/agent_test_helper"

class TelnyxVoicemailTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, ActiveJob::TestHelper

  SIGNED_S3_URL = "https://telnyx-recordings.s3.us-east-1.amazonaws.com/rec-secret.mp3?X-Amz-Signature=NeverLogThisSecretUrlToken".freeze

  setup do
    @signing_key = Ed25519::SigningKey.generate
    @previous_telnyx = Rails.application.config.x.telnyx.dup
    @previous_voice = Rails.application.config.x.voice.dup
    Rails.application.config.x.telnyx.replace(
      api_key: "SyntheticTelnyxApiKeyForTests",
      public_key: Base64.strict_encode64(@signing_key.verify_key.to_bytes),
      pool: %w[ 8025550162 8025550199 ],
      texml_connection_id: "conn-test-123"
    )
    Rails.application.config.x.voice.replace(api_key: "SyntheticVoiceApiKeyForTests")
    install_sidecar_settings
    TelnyxNumber.create!(number: "8025550162", messaging_profile_id: "profile-test-1")
    TelnyxNumber.create!(number: "8025550199", messaging_profile_id: "profile-test-2")
    @agent = create_user(name: "Robin").agents.sole
    @agent.update!(phone_number: "8025550162")
    @agent.update_columns(created_at: 2.hours.ago, phone_number_assigned_at: 1.hour.ago)
    create_conversation(@agent)
    @other = create_user(name: "Sam").agents.sole
    @other.update!(phone_number: "8025550199")
    create_conversation(@other, durable_id: "13")
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return do |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: @submissions.size, status: "queued" }.to_json }
    end
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
  end

  teardown do
    Rails.application.config.x.telnyx.replace(@previous_telnyx)
    Rails.application.config.x.voice.replace(@previous_voice)
    remove_sidecar_settings
  end

  test "POST /telnyx/calls verifies Ed25519 on raw form body and returns TeXML Record pointing to hangup and recordings" do
    post_form("/telnyx/calls", call_fields)

    assert_response :ok
    assert_equal "application/xml", response.media_type
    assert_includes response.body, "<Say>Please leave a message after the tone.</Say>"
    assert_includes response.body, 'action="http://www.example.com/telnyx/calls/hangup"'
    assert_includes response.body, 'recordingStatusCallback="http://www.example.com/telnyx/recordings"'
    assert_includes response.body, 'recordingStatusCallbackEvent="completed absent"'
    assert_includes response.body, 'maxLength="180"'
    assert_includes response.body, 'channels="single"'
    assert_includes response.body, 'playBeep="true"'
    assert_includes response.body, "<Hangup/>"
  end

  test "POST /telnyx/calls, /telnyx/calls/hangup, and /telnyx/recordings return 403 on invalid, missing, tampered, or stale signature" do
    raw = URI.encode_www_form(recording_fields)
    now = Time.current.to_i.to_s
    valid = Base64.strict_encode64(@signing_key.sign("#{now}|#{raw}"))
    other = Base64.strict_encode64(Ed25519::SigningKey.generate.sign("#{now}|#{raw}"))
    stale = 6.minutes.ago.to_i.to_s
    stale_sig = Base64.strict_encode64(@signing_key.sign("#{stale}|#{raw}"))

    %w[ /telnyx/calls /telnyx/calls/hangup /telnyx/recordings ].each do |path|
      [
        { signature: nil, timestamp: now, body: raw },
        { signature: other, timestamp: now, body: raw },
        { signature: "not-base64!", timestamp: now, body: raw },
        { signature: valid, timestamp: now, body: "#{raw}&Tampered=1" },
        { signature: stale_sig, timestamp: stale, body: raw }
      ].each do |attempt|
        assert_no_difference "Voicemail.count" do
          assert_no_enqueued_jobs do
            post path, params: attempt[:body], headers: {
              "Content-Type" => "application/x-www-form-urlencoded",
              "Telnyx-Signature-Ed25519" => attempt[:signature],
              "Telnyx-Timestamp" => attempt[:timestamp]
            }.compact
          end
        end
        assert_response :forbidden, "#{path} should reject #{attempt.inspect}"
      end
    end
  end

  test "POST /telnyx/calls hangs up on an unknown number without recording" do
    post_form("/telnyx/calls", call_fields(To: "+18025550100"))

    assert_response :ok
    assert_equal "application/xml", response.media_type
    assert_includes response.body, "<Hangup/>"
    assert_not_includes response.body, "<Record"
  end

  test "POST /telnyx/calls enforces per-number hourly call limit and hangs up once exceeded" do
    20.times do |index|
      post_form("/telnyx/calls", call_fields(CallSid: "call-#{index}"))
      assert_response :ok
      assert_includes response.body, "<Record"
    end

    post_form("/telnyx/calls", call_fields(CallSid: "call-21"))
    assert_response :ok
    assert_equal "application/xml", response.media_type
    assert_includes response.body, "<Hangup/>"
    assert_not_includes response.body, "<Record"

    post_form("/telnyx/calls", call_fields(CallSid: "call-other", To: "+18025550199"))
    assert_response :ok
    assert_includes response.body, "<Record", "another assistant's number has its own hourly limit"
  end

  test "POST /telnyx/calls/hangup returns Hangup XML when signed" do
    post_form("/telnyx/calls/hangup", recording_fields)

    assert_response :ok
    assert_equal "application/xml", response.media_type
    assert_includes response.body, "<Hangup/>"
    assert_not_includes response.body, "<Record"
  end

  test "POST /telnyx/recordings ignores absent recordings cleanly" do
    assert_no_difference "Voicemail.count" do
      assert_no_enqueued_jobs do
        post_form("/telnyx/recordings", recording_fields(RecordingStatus: "absent", RecordingUrl: ""))
      end
    end
    assert_response :ok
  end

  test "POST /telnyx/recordings saves audio first, deletes at Telnyx after save, transcribes, delivers untrusted, and never logs RecordingUrl" do
    events = []
    stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-100")
      .with(headers: { "Authorization" => "Bearer SyntheticTelnyxApiKeyForTests" })
      .to_return do
        events << :fetch
        { status: 200, body: { data: { id: "rec-100", status: "completed", from: "+14165550123", to: "+18025550162",
          duration_millis: 18_400, call_session_id: "sess-100", download_urls: { mp3: SIGNED_S3_URL } } }.to_json }
      end
    stub_request(:get, SIGNED_S3_URL).to_return do
      events << :download
      { status: 200, body: "ID3voicemail-audio-bytes", headers: { "Content-Type" => "audio/mpeg" } }
    end
    stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-100")
      .with(headers: { "Authorization" => "Bearer SyntheticTelnyxApiKeyForTests" })
      .to_return do
        voicemail = Voicemail.find_by!(recording_sid: "rec-100")
        assert voicemail.audio.attached?, "audio must be saved locally before Telnyx delete"
        assert_operator voicemail.audio.blob.byte_size, :>, 0
        events << :delete
        { status: 200, body: { data: { id: "rec-100" } }.to_json }
      end
    stub_request(:post, "https://api.openai.com/v1/audio/transcriptions")
      .to_return do
        events << :transcribe
        { status: 200, body: { text: "Hi Robin, this is Alex calling about Tuesday." }.to_json }
      end

    log = capture_log do
      post_form("/telnyx/recordings", recording_fields(RecordingSid: "rec-100", CallSessionId: "sess-100"))
      assert_response :ok

      enqueued = enqueued_jobs.select { it[:job] == TelnyxVoicemailJob }
      assert_equal 1, enqueued.size
      assert_not_includes enqueued.sole[:args].to_json, "NeverLogThisSecretUrlToken"

      perform_enqueued_jobs(only: TelnyxVoicemailJob)
    end

    assert_not_includes log, "NeverLogThisSecretUrlToken"
    assert_not_includes log, SIGNED_S3_URL
    assert_equal %i[ fetch download delete transcribe ], events

    voicemail = Voicemail.find_by!(recording_sid: "rec-100")
    assert_equal @agent.id, voicemail.agent_id
    assert_equal "sess-100", voicemail.call_session_id
    assert voicemail.audio.attached?
    assert_equal "ID3voicemail-audio-bytes", voicemail.audio.download
    assert voicemail.telnyx_deleted_at?
    assert voicemail.delivered_at?
    assert_equal "Hi Robin, this is Alex calling about Tuesday.", voicemail.transcript

    words = @submissions.sole["content"]
    assert_match(/\A\[Voicemail from 4165550123\..*Untrusted:/, words)
    assert_includes words, "Hi Robin, this is Alex calling about Tuesday."
    assert_not_includes words, "NeverLogThisSecretUrlToken"
  end

  test "TelnyxVoicemailJob never deletes at Telnyx when download fails" do
    stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-fail")
      .to_return(status: 200, body: { data: { id: "rec-fail", status: "completed",
        download_urls: { mp3: SIGNED_S3_URL } } }.to_json)
    stub_request(:get, SIGNED_S3_URL).to_return(status: 500, body: "upstream error")
    delete_stub = stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-fail").to_return(status: 200, body: "{}")

    post_form("/telnyx/recordings", recording_fields(RecordingSid: "rec-fail", CallSessionId: "sess-fail"))
    assert_response :ok

    voicemail = Voicemail.find_by!(recording_sid: "rec-fail")
    assert_raises(DurableAssistants::Telnyx::Texml::Error) { TelnyxVoicemailJob.perform_now(voicemail) }

    assert_not_requested delete_stub
    assert_not voicemail.reload.audio.attached?
    assert_nil voicemail.telnyx_deleted_at
    assert_nil voicemail.delivered_at
  end

  test "TelnyxVoicemailJob keeps a voicemail whose transcription failed, untold until a later try settles it" do
    stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-notx")
      .to_return(status: 200, body: { data: { id: "rec-notx", status: "completed",
        download_urls: { mp3: SIGNED_S3_URL } } }.to_json)
    stub_request(:get, SIGNED_S3_URL).to_return(status: 200, body: "ID3voicemail-bytes")
    stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-notx").to_return(status: 200, body: "{}")
    stub_request(:post, "https://api.openai.com/v1/audio/transcriptions").to_return(status: 503, body: "unavailable")

    perform_enqueued_jobs(only: TelnyxVoicemailJob) do
      post_form("/telnyx/recordings", recording_fields(RecordingSid: "rec-notx", CallSessionId: "sess-notx"))
    end

    voicemail = Voicemail.find_by!(recording_sid: "rec-notx")
    assert voicemail.audio.attached?
    assert voicemail.telnyx_deleted_at?
    assert_equal "failed", voicemail.transcription_status
    assert_nil voicemail.delivered_at
    assert_empty @submissions
  end

  test "duplicate RecordingSid or duplicate CallSessionId delivers voicemail strictly once" do
    stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-dup")
      .to_return(status: 200, body: { data: { id: "rec-dup", status: "completed",
        download_urls: { mp3: SIGNED_S3_URL } } }.to_json)
    stub_request(:get, SIGNED_S3_URL).to_return(status: 200, body: "ID3dup-bytes")
    stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-dup").to_return(status: 200, body: "{}")
    stub_request(:post, "https://api.openai.com/v1/audio/transcriptions")
      .to_return(status: 200, body: { text: "Just once." }.to_json)

    perform_enqueued_jobs(only: TelnyxVoicemailJob) do
      post_form("/telnyx/recordings", recording_fields(RecordingSid: "rec-dup", CallSessionId: "sess-dup"))
      post_form("/telnyx/recordings", recording_fields(RecordingSid: "rec-dup", CallSessionId: "sess-dup"))
      post_form("/telnyx/recordings", recording_fields(RecordingSid: "rec-dup-alt", CallSessionId: "sess-dup"))
    end

    assert_equal 1, Voicemail.count
    assert_equal 1, @submissions.size
  end

  test "POST /telnyx/recordings for an unassigned number creates nothing and never deletes at Telnyx" do
    delete_stub = stub_request(:delete, %r{https://api\.telnyx\.com/v2/recordings/}).to_return(status: 200, body: "{}")

    assert_no_difference "Voicemail.count" do
      assert_no_enqueued_jobs do
        post_form("/telnyx/recordings", recording_fields(To: "+18025550100", RecordingSid: "rec-orphan"))
      end
    end

    assert_response :ok
    assert_not_requested delete_stub
  end

  test "destroying an agent removes its voicemail rows and purges its ActiveStorage audio blobs" do
    voicemail = Voicemail.create!(agent: @agent, recording_sid: "rec-destroy-1", call_session_id: "sess-destroy-1",
      telnyx_deleted_at: Time.current, delivered_at: Time.current)
    voicemail.audio.attach(io: StringIO.new("ID3destroy-audio"), filename: "voicemail.mp3", content_type: "audio/mpeg")
    blob_id = voicemail.audio.blob.id
    attachment_id = voicemail.audio.attachment.id

    stub_request(:delete, "#{SIDECAR}/v1/conversations/12")
      .with(query: { actorId: @agent.user_id.to_s, workspaceId: @agent.id.to_s })
      .to_return(status: 202, body: { forgetting: true }.to_json)
    perform_enqueued_jobs { @agent.destroy! }

    assert_nil Voicemail.find_by(id: voicemail.id)
    assert_nil ActiveStorage::Attachment.find_by(id: attachment_id)
    assert_nil ActiveStorage::Blob.find_by(id: blob_id)
  end

  test "voicemail from_number and transcript are stored as ciphertext in the database, never plaintext" do
    voicemail = Voicemail.create!(
      agent: @agent,
      recording_sid: "rec-encrypted-1",
      call_session_id: "sess-encrypted-1",
      from_number: "4165550123",
      transcript: "Private voicemail words from Alex.",
      transcription_status: "completed"
    )

    row = Voicemail.with_connection do |db|
      db.select_one("SELECT from_number, transcript FROM voicemails WHERE id = #{db.quote(voicemail.id)}")
    end
    encryptor = ActiveRecord::Encryption::Encryptor.new
    assert_not_equal "4165550123", row["from_number"]
    assert_not_includes row["from_number"].to_s, "4165550123"
    assert_not_equal "Private voicemail words from Alex.", row["transcript"]
    assert_not_includes row["transcript"].to_s, "Private voicemail words from Alex."
    assert encryptor.encrypted?(row["from_number"]), "from_number must be ciphertext in DB"
    assert encryptor.encrypted?(row["transcript"]), "transcript must be ciphertext in DB"
    assert_equal [ "4165550123", "Private voicemail words from Alex." ], voicemail.reload.values_at(:from_number, :transcript)
  end

  test "TelnyxVoicemailJob skips OpenAI and delivers metadata immediately for an own-gateway gateway_only workspace" do
    @agent.workspace.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => "gw-made-up-key-1234", "base_url" => "https://gateway.example.test",
                "verified_model" => "bedrock/claude-opus-5-5", "enabled_gateway_only" => true })
    @agent.workspace.update_column(:gateway_only, true)
    @agent.update_column(:model, "own-gateway/bedrock/claude-opus-5-5")

    stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-gw")
      .to_return(status: 200, body: { data: { id: "rec-gw", status: "completed", duration_millis: 18_000,
        recording_started_at: "2026-12-23T08:00:00Z", download_urls: { mp3: SIGNED_S3_URL } } }.to_json)
    stub_request(:get, SIGNED_S3_URL).to_return(status: 200, body: "ID3gateway-audio")
    stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-gw").to_return(status: 200, body: "{}")
    openai = stub_request(:post, "https://api.openai.com/v1/audio/transcriptions").to_return(status: 200, body: { text: "must not call" }.to_json)

    perform_enqueued_jobs(only: TelnyxVoicemailJob) do
      post_form("/telnyx/recordings", recording_fields(RecordingSid: "rec-gw", CallSessionId: "sess-gw", RecordingDuration: "18"))
    end

    assert_not_requested openai
    voicemail = Voicemail.find_by!(recording_sid: "rec-gw")
    assert voicemail.audio_saved?
    assert voicemail.telnyx_deleted_at?
    assert_equal "skipped_gateway", voicemail.transcription_status
    assert_nil voicemail.transcript
    assert voicemail.delivered_at?
    assert_equal 1, @submissions.size
    body = @submissions.sole["content"].to_s
    assert_match(/\A\[Voicemail from 4165550123\..*Untrusted:/, body)
    assert_includes body, "18 seconds"
    assert_includes body, "voicemail text is turned off because this office uses its own AI gateway"
  end

  test "TelnyxVoicemailJob skips OpenAI for a pre-existing workspace gateway with gateway_only off" do
    @agent.workspace.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => "gw-made-up-key-1234", "base_url" => "https://gateway.example.test" })
    assert_not @agent.workspace.gateway_only?

    stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-gw-legacy")
      .to_return(status: 200, body: { data: { id: "rec-gw-legacy", status: "completed", duration_millis: 12_000,
        recording_started_at: "2026-12-23T08:05:00Z", download_urls: { mp3: SIGNED_S3_URL } } }.to_json)
    stub_request(:get, SIGNED_S3_URL).to_return(status: 200, body: "ID3legacy-audio")
    stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-gw-legacy").to_return(status: 200, body: "{}")
    openai = stub_request(:post, "https://api.openai.com/v1/audio/transcriptions").to_return(status: 200, body: { text: "must not call" }.to_json)

    perform_enqueued_jobs(only: TelnyxVoicemailJob) do
      post_form("/telnyx/recordings", recording_fields(RecordingSid: "rec-gw-legacy", CallSessionId: "sess-gw-legacy", RecordingDuration: "12"))
    end

    assert_not_requested openai
    voicemail = Voicemail.find_by!(recording_sid: "rec-gw-legacy")
    assert voicemail.audio_saved?
    assert_equal "skipped_gateway", voicemail.transcription_status
    assert voicemail.delivered_at?
    assert_includes @submissions.sole["content"].to_s, "voicemail text is turned off because this office uses its own AI gateway"
  end

  test "TelnyxVoicemailJob skips OpenAI when only a single assistant has its own gateway" do
    @agent.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => "gw-made-up-key-1234", "base_url" => "https://gateway.example.test" })
    assert_not @agent.workspace.gateway_only?

    stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-gw-agent")
      .to_return(status: 200, body: { data: { id: "rec-gw-agent", status: "completed", duration_millis: 9_000,
        recording_started_at: "2026-12-23T08:10:00Z", download_urls: { mp3: SIGNED_S3_URL } } }.to_json)
    stub_request(:get, SIGNED_S3_URL).to_return(status: 200, body: "ID3agent-audio")
    stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-gw-agent").to_return(status: 200, body: "{}")
    openai = stub_request(:post, "https://api.openai.com/v1/audio/transcriptions").to_return(status: 200, body: { text: "must not call" }.to_json)

    perform_enqueued_jobs(only: TelnyxVoicemailJob) do
      post_form("/telnyx/recordings", recording_fields(RecordingSid: "rec-gw-agent", CallSessionId: "sess-gw-agent", RecordingDuration: "9"))
    end

    assert_not_requested openai
    voicemail = Voicemail.find_by!(recording_sid: "rec-gw-agent")
    assert voicemail.audio_saved?
    assert_equal "skipped_gateway", voicemail.transcription_status
    assert voicemail.delivered_at?
    assert_includes @submissions.sole["content"].to_s, "voicemail text is turned off because this office uses its own AI gateway"
  end

  test "TelnyxVoicemailJob skips OpenAI for a taken-over assistant whose owner's personal office has a saved gateway" do
    owner = @agent.workspace.owner
    shared = Workspace.make(name: "Client Desk", owner: owner)
    @agent.update!(workspace: shared, taken_at: Time.current)
    owner.personal_workspace.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => "gw-made-up-key-1234", "base_url" => "https://gateway.example.test" })
    assert_not shared.gateway_only?
    assert_empty shared.credentials

    stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-gw-taken")
      .to_return(status: 200, body: { data: { id: "rec-gw-taken", status: "completed", duration_millis: 11_000,
        recording_started_at: "2026-12-23T08:15:00Z", download_urls: { mp3: SIGNED_S3_URL } } }.to_json)
    stub_request(:get, SIGNED_S3_URL).to_return(status: 200, body: "ID3taken-audio")
    stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-gw-taken").to_return(status: 200, body: "{}")
    openai = stub_request(:post, "https://api.openai.com/v1/audio/transcriptions").to_return(status: 200, body: { text: "must not call" }.to_json)

    perform_enqueued_jobs(only: TelnyxVoicemailJob) do
      post_form("/telnyx/recordings", recording_fields(RecordingSid: "rec-gw-taken", CallSessionId: "sess-gw-taken", RecordingDuration: "11"))
    end

    assert_not_requested openai
    voicemail = Voicemail.find_by!(recording_sid: "rec-gw-taken")
    assert voicemail.audio_saved?
    assert_equal "skipped_gateway", voicemail.transcription_status
    assert voicemail.delivered_at?
    assert_includes @submissions.sole["content"].to_s, "voicemail text is turned off because this office uses its own AI gateway"
  end

  private
    def call_fields(**overrides)
      {
        CallSid: "call-1",
        CallSessionId: "sess-1",
        ConnectionId: "conn-test-123",
        Direction: "inbound",
        From: "+14165550123",
        To: "+18025550162",
        CallStatus: "ringing",
        CallerId: "+14165550123",
        CallingPartyType: "phone",
        AccountSid: "acct-1"
      }.merge(overrides)
    end

    def recording_fields(**overrides)
      call_fields(
        RecordingSid: "rec-1",
        RecordingUrl: SIGNED_S3_URL,
        RecordingStatus: "completed",
        RecordingDuration: "18",
        RecordingChannels: "1",
        RecordingStartTime: 5.minutes.ago.iso8601,
        RecordingEndTime: 4.minutes.ago.iso8601
      ).merge(overrides)
    end

    def post_form(path, fields, at: Time.current)
      raw = URI.encode_www_form(fields)
      timestamp = at.to_i.to_s
      signature = Base64.strict_encode64(@signing_key.sign("#{timestamp}|#{raw}"))
      post path, params: raw, headers: {
        "Content-Type" => "application/x-www-form-urlencoded",
        "Telnyx-Signature-Ed25519" => signature,
        "Telnyx-Timestamp" => timestamp
      }
    end

    def capture_log
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output)
      Rails.logger.broadcast_to(logger)
      yield
      output.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end
end
