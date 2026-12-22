require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/wav_test_helper"

# The call bridge posts a placed call's audio when it ends, with the call trigger's own bearer, as it posts the
# transcript. Only a call made since OutboundCall::AUDIO_SINCE takes audio: the recordings
# from before then can never come in. Only a WAV, and once.
class VoiceCallRecordingsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include WavTestHelper

  TOKEN = "synthetic-trigger-token-0123".freeze

  setup do
    @conversation = create_conversation(create_user.agents.sole)
    invocation = @conversation.invocations.create!(task_id: "7", call_id: "call_1", tool_name: "place_call",
      arguments: { "number" => "15555550123", "purpose" => "Say hello." }, digest: "a" * 64, state: :succeeded)
    @call = OutboundCall.create!(invocation:, purpose: "Say hello.", created_at: OutboundCall::AUDIO_SINCE)
    @token_file = Tempfile.new("trigger-token").tap { it.write("#{TOKEN}\n"); it.close }
    @voice = Rails.application.config.x.voice
    @previous_voice = @voice.dup
    @voice.merge!(call_trigger_token_file: @token_file.path)
  end

  teardown do
    @voice.replace(@previous_voice)
    @token_file.unlink
  end

  test "a call made at the cutoff or later keeps the bridge's WAV, once" do
    post_recording(wav)
    assert_response :no_content
    assert @call.reload.audio.attached?
    assert_equal wav, @call.audio.download
    assert_equal "audio/wav", @call.audio.content_type

    assert_no_difference -> { ActiveStorage::Blob.count } do
      post_recording(wav("\x09\x00" * 8))
    end
    assert_response :no_content
    assert_equal wav, @call.reload.audio.download, "the first stays; posted again, nothing changes"
  end

  test "a call made before the cutoff takes no audio" do
    @call.update!(created_at: OutboundCall::AUDIO_SINCE - 1.second)
    assert_no_difference -> { ActiveStorage::Blob.count } do
      post_recording(wav)
    end
    assert_response :forbidden
    assert_not @call.reload.audio.attached?
  end

  test "each of audio/wav, audio/x-wav and audio/wave is a WAV" do
    %w[ audio/x-wav audio/wave ].each do |type|
      @call.audio.purge
      post_recording(wav, type:)
      assert_response :no_content, type
      assert @call.reload.audio.attached?, type
    end
  end

  # Falcon's request body (Protocol::Rack::Input) reads once: its rewind does nothing. The WAV is
  # copied out before anything reads it twice.
  test "a body that reads only once keeps the whole WAV" do
    status, = raw_post(wav, input: OneWayBody.new(wav))
    assert_equal 204, status
    assert_equal wav, @call.reload.audio.download
  end

  test "a post that doesn't say its length keeps nothing" do
    status, = raw_post(wav, length: nil)
    assert_equal 411, status
    assert_not @call.reload.audio.attached?
  end

  # Its length may be wrong: the copy itself stops past the cap. A smaller cap here stands in for 128 MB.
  test "a body that runs past the cap whatever its length said keeps nothing" do
    status, = with_audio_cap(wav.bytesize - 1) { raw_post(wav, length: 12) }
    assert_equal 413, status
    assert_not @call.reload.audio.attached?
    assert_equal 0, ActiveStorage::Blob.count

    status, = with_audio_cap(wav.bytesize) { raw_post(wav, length: 12) }
    assert_equal 204, status, "at the cap exactly, it is kept"
  end

  test "a wrong or missing bearer, another type, a file that isn't a WAV, one too big or one with no length keeps nothing" do
    post_recording(wav, token: "wrong-#{TOKEN}")
    assert_response :unauthorized
    post "/voice/calls/#{@call.key}/recording", params: wav, headers: { "Content-Type" => "audio/wav" }
    assert_response :unauthorized
    post_recording(wav, type: "text/plain")
    assert_response :unsupported_media_type
    post_recording(wav, type: "audio/mpeg")
    assert_response :unsupported_media_type
    post_recording("ID3\x04".b + wav)
    assert_response :unprocessable_content
    post_recording(wav.sub("WAVE", "AVI "))
    assert_response :unprocessable_content
    post_recording(wav, env: { "CONTENT_LENGTH" => (OutboundCall::AUDIO_BYTES + 1).to_s })
    assert_response :content_too_large
    post_recording(wav, key: "not-a-call")
    assert_response :not_found
    assert_not @call.reload.audio.attached?
    assert_equal 0, ActiveStorage::Blob.count
  end

  test "it answers nothing from outside the host" do
    post_recording(wav, headers: { "X-Forwarded-For" => "203.0.113.9" })
    assert_response :not_found
    assert_not @call.reload.audio.attached?
  end

  # As the transcript's POST: production's host check lets the bridge's post by the web container's name through.
  test "the bridge's post by the web container's own name passes production's host check, and nothing else does" do
    guard = ActionDispatch::HostAuthorization.new(Rails.application, [ "app.example" ], **Rails.application.config.host_authorization)
    reach = ->(method, path, body = nil) do
      env = Rack::MockRequest.env_for("http://lanyard-web#{path}", method:, input: body,
        "CONTENT_TYPE" => "audio/wav", "HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
      status, _, answer = guard.call(env)
      answer.close if answer.respond_to?(:close)
      status
    end

    assert_equal 204, reach.("POST", "/voice/calls/#{@call.key}/recording", wav)
    assert @call.reload.audio.attached?
    assert_equal 403, reach.("GET", "/voice/calls/#{@call.key}/recording")
    assert_equal 403, reach.("POST", "/voice/calls/#{@call.key}/recording/x", wav)
  end

  # A deleted agent's call is kept, for 90 days, as it was when the agent went; nothing more comes in for it.
  test "a deleted agent's call takes no audio, as if there were no call" do
    @call.invocation.conversation.agent.destroy!
    assert_no_difference -> { ActiveStorage::Blob.count } do
      post_recording(wav)
    end
    assert_response :not_found
    assert OutboundCall.exists?(@call.id), "kept" # tenancy-ok: the test checks the call itself
    assert_not @call.reload.audio.attached?
  end

  private
    # As Protocol::Rack::Input: read, and a rewind that does nothing.
    class OneWayBody
      def initialize(bytes) = @io = StringIO.new(bytes)
      def read(*) = @io.read(*)
      def rewind = false
      def close = nil
    end

    # The request as Rack hands it over, with the body and length the server gave, past any test client's own.
    def raw_post(body, input: StringIO.new(body), length: body.bytesize)
      env = Rack::MockRequest.env_for("/voice/calls/#{@call.key}/recording", method: "POST", input: body,
        "CONTENT_TYPE" => "audio/wav", "HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
      env["rack.input"] = input
      length ? env["CONTENT_LENGTH"] = length.to_s : env.delete("CONTENT_LENGTH")
      status, headers, answer = Rails.application.call(env)
      answer.close if answer.respond_to?(:close)
      [ status, headers ]
    end

    def with_audio_cap(bytes)
      cap = OutboundCall::AUDIO_BYTES
      silence_warnings { OutboundCall.const_set(:AUDIO_BYTES, bytes) }
      yield
    ensure
      silence_warnings { OutboundCall.const_set(:AUDIO_BYTES, cap) }
    end

    def post_recording(body, token: TOKEN, key: @call.key, type: "audio/wav", headers: {}, env: {})
      post "/voice/calls/#{key}/recording", params: body, env:,
        headers: { "Authorization" => "Bearer #{token}", "Content-Type" => type, **headers }
    end
end
