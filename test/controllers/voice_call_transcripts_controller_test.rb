require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class VoiceCallTranscriptsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  TOKEN = "synthetic-trigger-token-0123".freeze
  LINES = [ { "at" => 0, "speaker" => "agent", "words" => "Hello." }, { "at" => 1_500, "speaker" => "other", "words" => "Hi there." } ].freeze

  setup do
    @conversation = create_conversation(create_user.agents.sole)
    invocation = @conversation.invocations.create!(task_id: "7", call_id: "call_1", tool_name: "place_call",
      arguments: { "number" => "15555550123", "purpose" => "Say hello." }, digest: "a" * 64, state: :succeeded)
    @call = OutboundCall.create!(invocation:, purpose: "Say hello.")
    @token_file = Tempfile.new("trigger-token").tap { it.write("#{TOKEN}\n"); it.close }
    @voice = Rails.application.config.x.voice
    @previous_voice = @voice.dup
    @voice.merge!(call_trigger_token_file: @token_file.path)
  end

  teardown do
    @voice.replace(@previous_voice)
    @token_file.unlink
  end

  test "the gateway's transcript, with the trigger's bearer, is kept on its call and goes to the thread" do
    assert_enqueued_jobs(1, only: OutboundCallReportJob) { post_transcript({ lines: LINES, recording: "calls/abc.wav" }) }
    assert_response :no_content
    assert_equal LINES, @call.reload.transcript
    assert_equal "calls/abc.wav", @call.recording
    assert_not @call.failed?

    post_transcript({ lines: LINES })
    assert_response :no_content
    post_transcript({ lines: LINES.first(1) })
    assert_response :conflict
    assert_equal LINES, @call.reload.transcript
  end

  test "an answered call's transcript without the other side is kept, and the call failed" do
    post_transcript({ lines: LINES.first(1) })
    assert_response :no_content
    assert_equal OutboundCall::NO_OTHER_SIDE, @call.reload.failure
  end

  test "a wrong or missing bearer, a call it doesn't name, or lines that aren't a transcript record nothing" do
    post_transcript({ lines: LINES }, token: "wrong-#{TOKEN}")
    assert_response :unauthorized
    post "/voice/calls/#{@call.key}/transcript", params: { lines: LINES }, as: :json
    assert_response :unauthorized
    File.write(@token_file.path, "")
    post_transcript({ lines: LINES }, token: "")
    assert_response :unauthorized
    File.write(@token_file.path, "#{TOKEN}\n")

    post_transcript({ lines: LINES }, key: "not-a-call")
    assert_response :not_found
    [ { lines: "Caller: hi" }, { lines: [ { at: 0, speaker: "caller", words: "hi" } ] }, { lines: LINES, recording: "calls/a b.wav" } ].each do |body|
      post_transcript(body)
      assert_response :unprocessable_content, body.inspect
    end
    assert_nil @call.reload.ended_at
  end

  test "it answers nothing from outside the host" do
    post_transcript({ lines: LINES }, headers: { "X-Forwarded-For" => "203.0.113.9" })
    assert_response :not_found
    assert_nil @call.reload.ended_at
  end

  # Production's host check (config.hosts names only the public origin) with
  # its exclusions, in front of the app: the gateway posts by the web role's
  # container name, and only that POST gets past it.
  test "the gateway's post by the web container's own name passes production's host check, and nothing else does" do
    guard = ActionDispatch::HostAuthorization.new(Rails.application, [ "app.example" ], **Rails.application.config.host_authorization)
    reach = ->(method, path, body = nil) do
      env = Rack::MockRequest.env_for("http://lanyard-web#{path}", method:, input: body&.to_json,
        "CONTENT_TYPE" => "application/json", "HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
      status, _, answer = guard.call(env)
      answer.close if answer.respond_to?(:close) # Until it is closed, Rails.cache keeps what later tests write (LocalCache::Middleware).
      status
    end

    assert_equal 204, reach.("POST", "/voice/calls/#{@call.key}/transcript", { lines: LINES })
    assert_equal LINES, @call.reload.transcript
    assert_equal 403, reach.("GET", "/voice/calls/#{@call.key}/transcript")
    assert_equal 403, reach.("POST", "/voice/calls/#{@call.key}/transcript/more", { lines: LINES })
    assert_equal 403, reach.("POST", "/voice/webhooks", {})
  end

  private
    def post_transcript(body, token: TOKEN, key: @call.key, headers: {})
      post "/voice/calls/#{key}/transcript", params: body, as: :json, headers: { "Authorization" => "Bearer #{token}", **headers }
    end
end
