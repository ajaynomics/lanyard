require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class TelnyxVoicemailSweepJobTest < ActiveJob::TestCase
  include AgentTestHelper

  SIGNED_MP3 = "https://telnyx-recordings.s3.us-east-1.amazonaws.com/sweep-1.mp3?X-Amz-Signature=SweepSecret".freeze
  SUBMISSIONS = "#{SIDECAR}/v1/conversations/12/submissions".freeze

  setup do
    @previous_telnyx = Rails.application.config.x.telnyx.dup
    @previous_voice = Rails.application.config.x.voice.dup
    Rails.application.config.x.telnyx.replace(
      api_key: "SyntheticTelnyxApiKeyForTests",
      pool: %w[ 8025550162 ],
      texml_connection_id: "conn-test-123"
    )
    Rails.application.config.x.voice.replace(api_key: "SyntheticVoiceApiKeyForTests")
    install_sidecar_settings
    TelnyxNumber.create!(number: "8025550162", messaging_profile_id: "profile-test-1")
    @agent = create_user(name: "Robin").agents.sole
    @agent.update!(phone_number: "8025550162")
    @agent.update_columns(created_at: 2.hours.ago, phone_number_assigned_at: 1.hour.ago)
    create_conversation(@agent)
    @submissions = []
    take_submissions
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
  end

  teardown do
    Rails.application.config.x.telnyx.replace(@previous_telnyx)
    Rails.application.config.x.voice.replace(@previous_voice)
    remove_sidecar_settings
  end

  test "sweep recovers missed recordings across pages, skips duplicates by sid or call_session_id, and leaves unassigned numbers at Telnyx" do
    Voicemail.create!(
      agent: @agent, recording_sid: "rec-already", call_session_id: "sess-already",
      telnyx_deleted_at: Time.current, delivered_at: Time.current
    )

    stub_request(:get, "https://api.telnyx.com/v2/recordings")
      .with(query: { "filter[connection_id]" => "conn-test-123", "page[size]" => "50", "page[number]" => "1" })
      .to_return(status: 200, body: {
        data: [
          { id: "rec-already", call_session_id: "sess-already", status: "completed", from: "+14165550123", to: "+18025550162", duration_millis: 5_000 },
          { id: "rec-same-session", call_session_id: "sess-already", status: "completed", from: "+14165550123", to: "+18025550162", duration_millis: 5_000 },
          { id: "rec-unassigned", call_session_id: "sess-unassigned", status: "completed", from: "+14165550123", to: "+18025550100", duration_millis: 9_000 }
        ],
        meta: { total_pages: 2, page_number: 1 }
      }.to_json)
    stub_request(:get, "https://api.telnyx.com/v2/recordings")
      .with(query: { "filter[connection_id]" => "conn-test-123", "page[size]" => "50", "page[number]" => "2" })
      .to_return(status: 200, body: {
        data: [
          { id: "rec-missed", call_session_id: "sess-missed", status: "completed", from: "+14165550199", to: "+18025550162",
            duration_millis: 12_400, recording_started_at: 10.minutes.ago.iso8601, download_urls: { mp3: SIGNED_MP3 } }
        ],
        meta: { total_pages: 2, page_number: 2 }
      }.to_json)

    stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-missed")
      .to_return(status: 200, body: { data: { id: "rec-missed", status: "completed", download_urls: { mp3: SIGNED_MP3 } } }.to_json)
    stub_request(:get, SIGNED_MP3).to_return(status: 200, body: "ID3missed-audio")
    delete_missed = stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-missed").to_return(status: 200, body: "{}")
    delete_unassigned = stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-unassigned").to_return(status: 200, body: "{}")
    stub_request(:post, "https://api.openai.com/v1/audio/transcriptions")
      .to_return(status: 200, body: { text: "Recovered from sweep." }.to_json)

    perform_enqueued_jobs(only: TelnyxVoicemailJob) { TelnyxVoicemailSweepJob.perform_now }

    assert_requested delete_missed, times: 1
    assert_not_requested delete_unassigned
    assert_nil Voicemail.find_by(recording_sid: "rec-unassigned")
    assert_nil Voicemail.find_by(recording_sid: "rec-same-session")

    recovered = Voicemail.find_by!(recording_sid: "rec-missed")
    assert recovered.audio.attached?
    assert recovered.telnyx_deleted_at?
    assert recovered.delivered_at?
    assert_equal 12, recovered.duration_seconds
    assert_equal 1, @submissions.size
    assert_includes @submissions.sole["content"], "Recovered from sweep."
  end

  test "sweep retries pending Telnyx deletion for an already-saved voicemail" do
    saved = Voicemail.create!(agent: @agent, recording_sid: "rec-retry-del", call_session_id: "sess-retry-del",
      from_number: "4165550123", transcript: "Already transcribed.", transcription_status: "completed", delivered_at: Time.current)
    saved.audio.attach(io: StringIO.new("ID3saved"), filename: "voicemail.mp3", content_type: "audio/mpeg")

    stub_request(:get, "https://api.telnyx.com/v2/recordings")
      .with(query: { "filter[connection_id]" => "conn-test-123", "page[size]" => "50", "page[number]" => "1" })
      .to_return(status: 200, body: { data: [], meta: { total_pages: 1, page_number: 1 } }.to_json)
    delete_stub = stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-retry-del").to_return(status: 200, body: "{}")

    perform_enqueued_jobs(only: TelnyxVoicemailJob) { TelnyxVoicemailSweepJob.perform_now }

    assert_requested delete_stub, times: 1
    assert saved.reload.telnyx_deleted_at?
    assert_empty @submissions, "already delivered voicemail is not delivered again"
  end

  test "sweep does nothing when Telnyx API key is not configured" do
    with_setting(:telnyx, :api_key, nil) do
      TelnyxVoicemailSweepJob.perform_now
    end
    assert_not_requested :any, /telnyx\.com/
  end

  test "sweep leaves pre-assignment recordings untouched at Telnyx (never fetches, stores, delivers, or deletes)" do
    stub_request(:get, "https://api.telnyx.com/v2/recordings")
      .with(query: { "filter[connection_id]" => "conn-test-123", "page[size]" => "50", "page[number]" => "1" })
      .to_return(status: 200, body: {
        data: [
          { id: "rec-before-assign", call_session_id: "sess-before", status: "completed",
            from: "+14165550199", to: "+18025550162", duration_millis: 8_000,
            recording_started_at: 90.minutes.ago.iso8601, created_at: 90.minutes.ago.iso8601 }
        ],
        meta: { total_pages: 1, page_number: 1 }
      }.to_json)
    fetch_stub = stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-before-assign")
    delete_stub = stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-before-assign")

    perform_enqueued_jobs(only: TelnyxVoicemailJob) { TelnyxVoicemailSweepJob.perform_now }

    assert_not_requested fetch_stub
    assert_not_requested delete_stub
    assert_nil Voicemail.find_by(recording_sid: "rec-before-assign")
    assert_empty @submissions
  end

  test "sweep uses phone_number_assigned_at over created_at so prior-owner recordings on a recycled number never leak" do
    # Agent was created 2 days ago, but received this recycled number only 15 minutes ago.
    @agent.update_columns(created_at: 2.days.ago, phone_number_assigned_at: 15.minutes.ago)

    stub_request(:get, "https://api.telnyx.com/v2/recordings")
      .with(query: { "filter[connection_id]" => "conn-test-123", "page[size]" => "50", "page[number]" => "1" })
      .to_return(status: 200, body: {
        data: [
          { id: "rec-prior-owner", call_session_id: "sess-prior", status: "completed",
            from: "+14165550199", to: "+18025550162", duration_millis: 10_000,
            recording_started_at: 1.hour.ago.iso8601, created_at: 1.hour.ago.iso8601 }
        ],
        meta: { total_pages: 1, page_number: 1 }
      }.to_json)
    fetch_stub = stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-prior-owner")
    delete_stub = stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-prior-owner")

    perform_enqueued_jobs(only: TelnyxVoicemailJob) { TelnyxVoicemailSweepJob.perform_now }

    assert_not_requested fetch_stub
    assert_not_requested delete_stub
    assert_nil Voicemail.find_by(recording_sid: "rec-prior-owner")
    assert_empty @submissions
  end

  test "sweep skips recordings with missing or unparseable timestamps and leaves them untouched at Telnyx" do
    stub_request(:get, "https://api.telnyx.com/v2/recordings")
      .with(query: { "filter[connection_id]" => "conn-test-123", "page[size]" => "50", "page[number]" => "1" })
      .to_return(status: 200, body: {
        data: [
          { id: "rec-no-time", call_session_id: "sess-no-time", status: "completed",
            from: "+14165550199", to: "+18025550162", duration_millis: 6_000 },
          { id: "rec-bad-time", call_session_id: "sess-bad-time", status: "completed",
            from: "+14165550199", to: "+18025550162", duration_millis: 6_000,
            recording_started_at: "not-a-timestamp", created_at: "still-not-a-timestamp" }
        ],
        meta: { total_pages: 1, page_number: 1 }
      }.to_json)
    delete_stub = stub_request(:delete, %r{https://api\.telnyx\.com/v2/recordings/})

    perform_enqueued_jobs(only: TelnyxVoicemailJob) { TelnyxVoicemailSweepJob.perform_now }

    assert_not_requested delete_stub
    assert_equal 0, Voicemail.count
    assert_empty @submissions
  end

  # The thread's page and the assistant both have the text: Rails' message is the copy of what the assistant was sent.
  test "without VOICE__API_KEY a voicemail waits; once the key is added it is told once, with its text, in the saved message" do
    voicemail = claimed("nokey")
    with_setting(:voice, :api_key, nil) do
      TelnyxVoicemailJob.perform_now(voicemail)
      sweep
    end

    assert voicemail.reload.audio_saved?, "its recording is kept meanwhile"
    assert voicemail.telnyx_deleted_at?
    assert_equal [ "pending", 0, nil ], voicemail.values_at(:transcription_status, :transcription_attempts, :delivered_at)
    assert_empty @submissions

    record_what_is_sent
    tx_stub = stub_transcription({ status: 200, body: { text: "Caught up after key added." }.to_json })
    2.times { sweep }

    assert_requested tx_stub, times: 1
    assert_equal [ "completed", "Caught up after key added." ], voicemail.reload.values_at(:transcription_status, :transcript)
    assert voicemail.delivered_at?
    assert_match(/\A\[Voicemail from 4165550123\..*Untrusted:/, @submissions.sole["content"])
    assert_includes @submissions.sole["content"], "Caught up after key added."
    message = @agent.conversation.messages.find_by!(request_id: request_id(voicemail))
    assert_includes message.content, "Caught up after key added."
    assert_equal "Voicemail", message.incoming.channel
  end

  test "a transcription that fails and later succeeds is told once, with its text" do
    voicemail = claimed("flaky-tx")
    stub_transcription({ status: 503, body: "unavailable" }, { status: 200, body: { text: "Recovered after outage." }.to_json })

    TelnyxVoicemailJob.perform_now(voicemail)
    assert_equal [ "failed", 1, nil ], voicemail.reload.values_at(:transcription_status, :transcription_attempts, :delivered_at)
    assert_empty @submissions

    2.times { sweep }

    assert_equal [ "completed", "Recovered after outage.", 2 ], voicemail.reload.values_at(:transcription_status, :transcript, :transcription_attempts)
    assert_equal [ request_id(voicemail) ], @submissions.pluck("requestId")
    assert_includes @submissions.sole["content"], "Recovered after outage."
  end

  test "a voicemail that can't be transcribed after every try is told once without its text, never lost" do
    voicemail = claimed("never-tx")
    tx_stub = stub_transcription({ status: 503, body: "unavailable" })

    (Voicemail::MAX_TRANSCRIPTION_ATTEMPTS - 1).times { |tried| tried.zero? ? TelnyxVoicemailJob.perform_now(voicemail) : sweep }
    assert_empty @submissions
    assert_nil voicemail.reload.delivered_at

    2.times { sweep }

    assert_requested tx_stub, times: Voicemail::MAX_TRANSCRIPTION_ATTEMPTS
    assert_equal "failed", voicemail.reload.transcription_status
    assert voicemail.delivered_at?
    assert_includes @submissions.sole["content"], "There is a saved voicemail recording, but no words could be written out from it."
  end

  test "one that waited months for the key is transcribed when it comes, and tried again though it fails the first time" do
    voicemail = claimed("waited", recorded_at: 60.days.ago, created_at: 60.days.ago)
    with_setting(:voice, :api_key, nil) { TelnyxVoicemailJob.perform_now(voicemail) }
    stub_transcription({ status: 503, body: "unavailable" }, { status: 200, body: { text: "Waited for the key." }.to_json })

    2.times { sweep }

    assert_equal [ "completed", "Waited for the key." ], voicemail.reload.values_at(:transcription_status, :transcript)
    assert_includes @submissions.sole["content"], "Waited for the key."
  end

  test "a recording with no words in it is told as having none" do
    voicemail = claimed("silent")
    stub_transcription({ status: 200, body: { text: " " }.to_json })

    TelnyxVoicemailJob.perform_now(voicemail)
    sweep

    assert voicemail.reload.delivered_at?
    assert_includes @submissions.sole["content"], "There is a saved voicemail recording, but no words could be written out from it."
  end

  # The send is kept and goes again by itself (Conversation::Submission.left_behind), with its text in it.
  test "a voicemail whose send failed was prepared once, with its text, and the next sweep sends no second" do
    voicemail = claimed("unsent")
    stub_transcription({ status: 200, body: { text: "Written before the send failed." }.to_json })
    stub_request(:post, SUBMISSIONS).to_return(status: 503, body: { error: "unavailable" }.to_json)
    assert_raises(DurableAssistants::PiDurable::Client::Error) { TelnyxVoicemailJob.perform_now(voicemail) }
    assert_nil voicemail.reload.delivered_at

    take_submissions
    sweep

    assert voicemail.reload.delivered_at?
    assert_empty @submissions
    assert_includes @agent.conversation.submissions.find_by!(request_id: request_id(voicemail)).payload, "Written before the send failed."
  end

  private
    # A voicemail just claimed, its recording still at Telnyx.
    def claimed(name, **attributes)
      stub_request(:get, "https://api.telnyx.com/v2/recordings/rec-#{name}")
        .to_return(status: 200, body: { data: { id: "rec-#{name}", status: "completed", download_urls: { mp3: SIGNED_MP3 } } }.to_json)
      stub_request(:get, SIGNED_MP3).to_return(status: 200, body: "ID3saved-audio")
      stub_request(:delete, "https://api.telnyx.com/v2/recordings/rec-#{name}").to_return(status: 200, body: "{}")
      Voicemail.create!(agent: @agent, recording_sid: "rec-#{name}", call_session_id: "sess-#{name}",
        from_number: "4165550123", duration_seconds: 14, recorded_at: 5.minutes.ago, **attributes)
    end

    def sweep
      stub_request(:get, "https://api.telnyx.com/v2/recordings")
        .with(query: { "filter[connection_id]" => "conn-test-123", "page[size]" => "50", "page[number]" => "1" })
        .to_return(status: 200, body: { data: [], meta: { total_pages: 1, page_number: 1 } }.to_json)
      perform_enqueued_jobs(only: TelnyxVoicemailJob) { TelnyxVoicemailSweepJob.perform_now }
    end

    def take_submissions
      stub_request(:post, SUBMISSIONS).to_return do |request|
        @submissions << JSON.parse(request.body)
        { status: 202, body: { id: @submissions.size, status: "queued" }.to_json }
      end
    end

    # The sidecar's thread has each message it was sent, so Rails saves its copy (Conversation#pull).
    def record_what_is_sent
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return do
        entries = @submissions.each.with_index(1).map do |sent, number|
          { id: "e-#{number}", entryId: number, role: "user", content: sent["content"], requestId: sent["requestId"], author: sent["author"] }
        end
        { status: 200, body: { entries:, cursor: entries.size, more: false }.to_json }
      end
    end

    def stub_transcription(*answers) = stub_request(:post, "https://api.openai.com/v1/audio/transcriptions").to_return(*answers)

    def request_id(voicemail) = "voicemail:#{@agent.id}:#{voicemail.id}"
end
