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
    @posted, @request_ids = [], []
    @report = stub_request(:post, "#{@url}/phone-reports").to_return do |request|
      @posted << JSON.parse(request.body).fetch("content")
      @request_ids << JSON.parse(request.body).fetch("requestId")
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
    assert_equal [ "outbound-call:#{@call.id}" ], @request_ids
    assert_no_match(/Part \d+ of/, @posted.sole)
  end

  test "the same transcript again is accepted; a different one is refused" do
    assert @call.record(BOTH_SIDES)
    assert @call.record(BOTH_SIDES.map(&:dup))
    assert_not @call.record(BOTH_SIDES.first(1))
    assert_equal BOTH_SIDES, @call.reload.transcript
  end

  # Lanyard call 76 (bug b6cd2240): a 4,253-byte transcript was cut at the notice's limit, and the shop's price
  # answer, past the cut, never reached the agent. Nothing it can read keeps the rest, so the whole of it is told.
  test "a transcript too long for one notice reaches the thread whole, in numbered parts, each within the limit" do
    long = 40.times.map { |index| { "at" => index * 3_000, "speaker" => index.even? ? "agent" : "other", "words" => ("Line #{index}: the price is €12, café au lait, " * 2).strip } }
    long.last["words"] += "." * (4_253 - OutboundCall.new(transcript: long).lines_text.bytesize)
    words = OutboundCall.new(transcript: long).lines_text
    assert_equal 4_253, words.bytesize

    perform_enqueued_jobs { assert @call.record(long, recording: "calls/abc123.wav") }

    assert_equal [ "outbound-call:#{@call.id}:1", "outbound-call:#{@call.id}:2" ], @request_ids
    assert_includes @posted.first, "The call to 15555550123 ended. Its transcript, both sides, times from the start: Part 1 of 2."
    assert_includes @posted.second, "The call to 15555550123, its transcript continued. Part 2 of 2."
    notices = @posted.map { it.split("\n\n", 2).last }
    notices.each { assert_operator it.bytesize, :<=, OutboundCall::NOTICE_LIMIT }
    assert_equal words, notices.map { it.split("\n\n", 2).last }.join("\n")
    assert_no_match(/kept with the call|cut here/i, @posted.join)
    assert @call.reload.reported_at
  end

  test "a part the thread didn't take is told again with the same words under the same id, and none is skipped" do
    long = 200.times.map { |index| { "at" => index * 1_000, "speaker" => index.even? ? "agent" : "other", "words" => "word " * 20 } }
    @call.record(long)
    calls = 0
    stub_request(:post, "#{@url}/phone-reports").to_return do |request|
      calls += 1
      next { status: 503, body: "{}" } if calls == 2
      @posted << JSON.parse(request.body).fetch("content")
      @request_ids << JSON.parse(request.body).fetch("requestId")
      { body: { id: 7 }.to_json }
    end

    assert_raises(DurableAssistants::PiDurable::Client::Error) { @call.reload.report }
    assert_nil @call.reload.reported_at
    @call.report

    first, *again = @request_ids
    assert_equal "outbound-call:#{@call.id}:1", first
    assert_equal first, again.first
    assert_equal @posted.first, @posted.second
    parts = again.size
    assert_operator parts, :>, 2
    assert_equal (1..parts).map { "outbound-call:#{@call.id}:#{it}" }, again
    assert @call.reload.reported_at
  end

  test "a line longer than a notice is split between parts, whole characters only" do
    huge = [ { "at" => 0, "speaker" => "agent", "words" => "Hello." }, { "at" => 1_000, "speaker" => "other", "words" => "é😀" * 1_000 } ]
    perform_enqueued_jobs { @call.record(huge) }

    notices = @posted.map { it.split("\n\n", 2).last }
    assert_operator notices.size, :>, 1
    notices.each { assert it.valid_encoding? && it.bytesize <= OutboundCall::NOTICE_LIMIT }
    assert_equal @call.reload.lines_text.delete("\n"), notices.map { it.split("\n\n", 2).last }.join.delete("\n")
  end

  test "a transcript whose transcription failed keeps the call ended, stores the marker without failing the call, and tells the owner" do
    perform_enqueued_jobs { assert @call.record(BOTH_SIDES, transcription_failed: true) }

    @call.reload
    assert_not @call.failed?
    assert @call.transcription_failed?
    assert_equal OutboundCall::TRANSCRIPTION_FAILED, @call.failure
    assert_equal "Some of the other side’s words may be missing: the full transcript didn’t finish, so this is what was heard live.", OutboundCall::TRANSCRIPTION_FAILED
    assert_not_includes @posted.sole, "The call to 15555550123 failed."

    message = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: @posted.sole)
    expected_body = "The call to 15555550123 ended. #{OutboundCall::NO_RECORDING} Its transcript, both sides, times from the start:\n#{OutboundCall::TRANSCRIPTION_FAILED}\n\n[00:00] You: Hello, this is an automated assistant calling for a customer.\n[00:04] Them: Sure, we can hold it until six.\n[01:05] You: Thank you."
    assert_equal expected_body, message.incoming.body

    rendered = ApplicationController.render(partial: "messages/message", locals: { message: message })
    assert_includes rendered, OutboundCall::TRANSCRIPTION_FAILED
    assert_includes rendered, "Sure, we can hold it until six."
  end

  # The bridge sends recording: null when it wrote no WAV (its "NOT RECORDED: the notice never played");
  # the thread is told so plainly, and never a recording's file name.
  test "a call the bridge made no recording of says so plainly; one it recorded names no file" do
    assert_equal "The call bridge made no recording of this call.", OutboundCall::NO_RECORDING
    perform_enqueued_jobs { assert @call.record(BOTH_SIDES, recording: nil) }
    assert_includes @posted.sole, "The call to 15555550123 ended. #{OutboundCall::NO_RECORDING} Its transcript, both sides, times from the start:\n\n[00:00] You:"

    recorded = another_call(2, "Recorded.")
    perform_enqueued_jobs { assert recorded.record(BOTH_SIDES, recording: "voice-bridge:abc123.wav") }
    assert_includes @posted.last, "The call to 15555550123 ended. Its transcript, both sides, times from the start:"
    assert_no_match(/no recording|abc123|\.wav/i, @posted.last)

    empty = another_call(3, "Empty.")
    perform_enqueued_jobs { assert empty.record([], recording: nil) }
    assert_equal "The call to 15555550123 failed. #{OutboundCall::NO_TRANSCRIPT} #{OutboundCall::NO_RECORDING}", @posted.last.split("\n\n", 2).last
    assert_equal 3, @posted.size
  end

  test "a call whose transcript never came back is not said to have no recording: nothing from the bridge says so" do
    perform_enqueued_jobs { OutboundCallReportJob.perform_later(@call, give_up: true) }
    assert_equal "The call to 15555550123 failed. #{OutboundCall::NO_TRANSCRIPT}", @posted.sole.split("\n\n", 2).last
  end

  test "a missing other side or empty transcript keeps its failure even when transcription_failed is true" do
    agent_only = BOTH_SIDES.select { it["speaker"] == "agent" }
    perform_enqueued_jobs { assert @call.record(agent_only, transcription_failed: true) }

    assert @call.reload.failed?
    assert_not @call.transcription_failed?
    assert_equal OutboundCall::NO_OTHER_SIDE, @call.failure

    second_invocation = @conversation.invocations.create!(task_id: "8", call_id: "call_2", tool_name: "place_call",
      arguments: { "number" => "15555550124", "purpose" => "Empty call." }, digest: "b" * 64, state: :succeeded)
    empty_call = OutboundCall.create!(invocation: second_invocation, purpose: "Empty call.")
    perform_enqueued_jobs { assert empty_call.record([], transcription_failed: true) }

    assert empty_call.reload.failed?
    assert_not empty_call.transcription_failed?
    assert_equal OutboundCall::NO_TRANSCRIPT, empty_call.failure
  end

  # The bridge left our opener on voicemail (the voice bridge's voicemail_left): a result, not a failure.
  # Never that anyone answered or heard it (Wren's #1589): only that the message was left, with nobody's words heard.
  test "a message left on voicemail, with none of the other side's words, is the call's result and claims no one heard it" do
    agent_only = BOTH_SIDES.select { it["speaker"] == "agent" }
    perform_enqueued_jobs { assert @call.record(agent_only, recording: "calls/vm.wav", voicemail_left: true) }

    @call.reload
    assert_not @call.failed?
    assert @call.voicemail_left?
    assert_equal OutboundCall::VOICEMAIL_LEFT, @call.failure
    assert_includes @posted.sole, "The call to 15555550123 ended. #{OutboundCall::VOICEMAIL_LEFT} Its transcript, both sides, times from the start:"
    assert_includes @posted.sole, "[00:00] You: Hello, this is an automated assistant"
    assert_not_includes @posted.sole, "failed"
    assert_not_includes @posted.sole, "Them:"
    assert_match(/left your message on voicemail/, OutboundCall::VOICEMAIL_LEFT)
    assert_match(/none of the other side’s words, so whether anyone has heard it is unknown/, OutboundCall::VOICEMAIL_LEFT)
    assert_no_match(/picked up|answered/i, @posted.sole, "never that anyone picked up")
  end

  test "without voicemail_left, or with it false, none of the other side's words still fails the call" do
    agent_only = BOTH_SIDES.select { it["speaker"] == "agent" }
    perform_enqueued_jobs { assert @call.record(agent_only, voicemail_left: false) }

    assert @call.reload.failed?
    assert_not @call.voicemail_left?
    assert_equal OutboundCall::NO_OTHER_SIDE, @call.failure
  end

  test "voicemail_left with a failed transcription is still a message left; with no lines at all the call failed" do
    agent_only = BOTH_SIDES.select { it["speaker"] == "agent" }
    perform_enqueued_jobs { assert @call.record(agent_only, voicemail_left: true, transcription_failed: true) }
    assert_not @call.reload.failed?
    assert_equal OutboundCall::VOICEMAIL_LEFT, @call.failure

    second_invocation = @conversation.invocations.create!(task_id: "10", call_id: "call_4", tool_name: "place_call",
      arguments: { "number" => "15555550126", "purpose" => "Empty voicemail." }, digest: "d" * 64, state: :succeeded)
    empty_call = OutboundCall.create!(invocation: second_invocation, purpose: "Empty voicemail.")
    perform_enqueued_jobs { assert empty_call.record([], voicemail_left: true) }
    assert empty_call.reload.failed?
    assert_equal OutboundCall::NO_TRANSCRIPT, empty_call.failure
  end

  # Words from the other side: someone or something spoke after the notice, so it is told as any call is, both sides.
  test "voicemail_left with the other side's words is told as an ordinary call, never only as a message left" do
    perform_enqueued_jobs { assert @call.record(BOTH_SIDES, recording: "calls/vm.wav", voicemail_left: true) }

    @call.reload
    assert_not @call.failed?
    assert_not @call.voicemail_left?
    assert_nil @call.failure
    assert_includes @posted.sole, "The call to 15555550123 ended. Its transcript, both sides, times from the start:"
    assert_includes @posted.sole, "Them: Sure, we can hold it until six."
    assert_not_includes @posted.sole, OutboundCall::VOICEMAIL_LEFT

    second_invocation = @conversation.invocations.create!(task_id: "11", call_id: "call_5", tool_name: "place_call",
      arguments: { "number" => "15555550127", "purpose" => "Partial." }, digest: "e" * 64, state: :succeeded)
    partial = OutboundCall.create!(invocation: second_invocation, purpose: "Partial.")
    assert partial.record(BOTH_SIDES, voicemail_left: true, transcription_failed: true)
    assert partial.transcription_failed?
  end

  test "repeat transcripts must match whether a message was left on voicemail" do
    agent_only = BOTH_SIDES.select { it["speaker"] == "agent" }
    assert @call.record(agent_only, voicemail_left: true)
    assert @call.record(agent_only.map(&:dup), voicemail_left: true)
    assert_not @call.record(agent_only, voicemail_left: false)
    assert_equal OutboundCall::VOICEMAIL_LEFT, @call.reload.failure
  end

  test "repeat transcripts must match whether transcription failed" do
    assert @call.record(BOTH_SIDES, transcription_failed: true)
    assert @call.record(BOTH_SIDES.map(&:dup), transcription_failed: true)
    assert_not @call.record(BOTH_SIDES, transcription_failed: false)
    assert_equal OutboundCall::TRANSCRIPTION_FAILED, @call.reload.failure

    second_invocation = @conversation.invocations.create!(task_id: "9", call_id: "call_3", tool_name: "place_call",
      arguments: { "number" => "15555550125", "purpose" => "Clean call." }, digest: "c" * 64, state: :succeeded)
    clean_call = OutboundCall.create!(invocation: second_invocation, purpose: "Clean call.")
    assert clean_call.record(BOTH_SIDES)
    assert clean_call.record(BOTH_SIDES, transcription_failed: false)
    assert_not clean_call.record(BOTH_SIDES, transcription_failed: true)
    assert_nil clean_call.reload.failure
  end

  # The audio is the owner's to hear (OutboundCalls::RecordingsController): what the thread hears, and so the model
  # and the sidecar, carries no word of it, its link or its file.
  test "a call's audio reaches neither the thread nor the sidecar" do
    @call.audio.attach(io: StringIO.new("RIFF\x24\x00\x00\x00WAVE".b), filename: "call.wav", content_type: "audio/wav")
    perform_enqueued_jobs { assert @call.record(BOTH_SIDES) }
    perform_enqueued_jobs { OutboundCallReportJob.perform_later(@call.reload, give_up: true) }

    sent = []
    assert_requested(:post, "#{@url}/phone-reports", times: 1) { sent << it.body; true }
    blob = @call.audio.blob
    [ blob.key, blob.signed_id, "/outbound_calls/#{@call.id}/recording", "call.wav", "RIFF" ].each do |trace|
      assert_not_includes sent.sole, trace
    end
    assert_includes @posted.sole, "The call to 15555550123 ended."
  end

  test "an upload is copied out a piece at a time, from a body that reads once, and dropped past its limit" do
    body = "RIFF\x24\x00\x00\x00WAVE".b + ("\x01".b * 20)
    one_way = Object.new.tap { |io| source = StringIO.new(body); io.define_singleton_method(:read) { |*args| source.read(*args) } }
    file = OutboundCall.copy_upload(one_way, limit: body.bytesize)
    assert_equal body, file.read
    file.rewind
    assert OutboundCall.wav?(file)
    assert_equal body, file.read, "read again from the start"
    file.close!

    assert_nil OutboundCall.copy_upload(StringIO.new(body), limit: body.bytesize - 1)
  end

  test "only a call made at or after the cutoff takes audio" do
    @call.update!(created_at: OutboundCall::AUDIO_SINCE)
    assert @call.takes_audio?
    @call.update!(created_at: OutboundCall::AUDIO_SINCE - 1.second)
    assert_not @call.takes_audio?
    assert_equal Time.utc(2026, 12, 17, 5, 23, 11), OutboundCall::AUDIO_SINCE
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

  private
    # Another call from the same thread to the same number: one call to an invocation.
    def another_call(n, purpose)
      invocation = @conversation.invocations.create!(task_id: (7 + n).to_s, call_id: "call_#{n}", tool_name: "place_call",
        arguments: { "number" => "15555550123", "purpose" => purpose }, digest: n.to_s * 64, state: :succeeded)
      OutboundCall.create!(invocation:, purpose:)
    end
end
