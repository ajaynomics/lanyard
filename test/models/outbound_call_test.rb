require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class OutboundCallTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActiveJob::TestHelper

  BOTH_SIDES = [
    { "at" => 0, "speaker" => "agent", "words" => "Hello, this is an automated assistant calling for a customer." },
    { "at" => 4_200, "speaker" => "other", "words" => "Sure, we can hold it until six." },
    { "at" => 65_500, "speaker" => "agent", "words" => "Thank you." }
  ].freeze

  setup do
    install_sidecar_settings
    @conversation = create_conversation(create_user.agents.sole)
    invocation = @conversation.invocations.create!(task_id: "7", call_id: "call_1", tool_name: "place_call",
      arguments: { "number" => "15555550123", "purpose" => "Ask them to hold the order." }, digest: "a" * 64, state: :succeeded)
    @call = OutboundCall.create!(invocation:, purpose: "Ask them to hold the order.")
    @url = "#{SIDECAR}/v1/conversations/12"
    @posted = []
    @report = stub_request(:post, "#{@url}/phone-reports").to_return do |request|
      @posted << JSON.parse(request.body).fetch("content")
      { body: { id: 7 }.to_json }
    end
    stub_request(:get, %r{\A#{@url}/entries}).to_return(body: { entries: [], cursor: nil }.to_json)
  end

  teardown { remove_sidecar_settings }

  test "an answered call whose transcript never comes back has failed, and its thread hears so once" do
    perform_enqueued_jobs { OutboundCallReportJob.perform_later(@call, give_up: true) }
    OutboundCallReportJob.perform_now(@call.reload, give_up: true)

    assert @call.reload.failed?
    assert_equal OutboundCall::NO_TRANSCRIPT, @call.failure
    assert_requested @report, times: 1
    assert_includes @posted.sole, "The call to 15555550123 failed. #{OutboundCall::NO_TRANSCRIPT}"
  end

  test "a transcript with none of the other side's words fails the call: quiet speech the transcript lost is not a success" do
    agent_only = BOTH_SIDES.select { it["speaker"] == "agent" } + [ { "at" => 9_000, "speaker" => "other", "words" => " " } ]
    perform_enqueued_jobs { assert @call.record(agent_only) }

    assert @call.reload.failed?
    assert_equal OutboundCall::NO_OTHER_SIDE, @call.failure
    assert_includes @posted.sole, "The call to 15555550123 failed. #{OutboundCall::NO_OTHER_SIDE}"
    assert_includes @posted.sole, "[00:00] You: Hello, this is an automated assistant"
  end

  test "an empty transcript fails the call" do
    perform_enqueued_jobs { assert @call.record([]) }
    assert_equal OutboundCall::NO_TRANSCRIPT, @call.reload.failure
  end

  test "a two-sided transcript is kept with its times, encrypted, and reaches the thread that asked, once" do
    perform_enqueued_jobs { assert @call.record(BOTH_SIDES, recording: "calls/abc123.wav") }
    perform_enqueued_jobs { OutboundCallReportJob.perform_later(@call.reload, give_up: true) }

    @call.reload
    assert_not @call.failed?
    assert_equal BOTH_SIDES, @call.transcript
    assert_equal "calls/abc123.wav", @call.recording
    assert_equal @conversation.invocations.find_by!(call_id: "call_1"), @call.invocation
    assert_not_includes OutboundCall.connection.select_value("SELECT transcript FROM outbound_calls WHERE id = #{@call.id}").to_s, "hold it until six"
    assert_requested @report, times: 1
    assert_includes @posted.sole, "The call to 15555550123 ended."
    assert_includes @posted.sole, "[00:04] Them: Sure, we can hold it until six.\n[01:05] You: Thank you."
  end

  test "the same transcript again is accepted; a different one is refused" do
    assert @call.record(BOTH_SIDES)
    assert @call.record(BOTH_SIDES.map(&:dup))
    assert_not @call.record(BOTH_SIDES.first(1))
    assert_equal BOTH_SIDES, @call.reload.transcript
  end

  test "a long transcript is cut to fit the thread's notice, saying so, and kept whole on the call" do
    long = 200.times.map { |index| { "at" => index * 1_000, "speaker" => index.even? ? "agent" : "other", "words" => "word " * 20 } }
    perform_enqueued_jobs { @call.record(long) }

    assert_operator @posted.sole.bytesize, :<, 4.kilobytes
    assert_includes @posted.sole, "(cut here; the whole transcript is kept with the call)"
    assert_equal 200, @call.reload.transcript.size
  end

  test "lines are each a speaker, a time from the start, and words" do
    assert OutboundCall.lines?(BOTH_SIDES)
    assert OutboundCall.lines?([])
    [ nil, "Caller: hi", [ "hi" ], [ { "at" => 0, "speaker" => "caller", "words" => "hi" } ],
      [ { "at" => -1, "speaker" => "other", "words" => "hi" } ], [ { "at" => "0", "speaker" => "other", "words" => "hi" } ],
      [ { "at" => 0, "speaker" => "other" } ], [ { "at" => 0, "speaker" => "other", "words" => "hi", "extra" => 1 } ] ].each do |lines|
      assert_not OutboundCall.lines?(lines), lines.inspect
    end
  end
end
