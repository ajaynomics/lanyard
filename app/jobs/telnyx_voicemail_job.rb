# Processes a claimed Telnyx voicemail in strict save-before-delete order:
# 1. Fetch recording metadata via GET /v2/recordings/{RecordingSid} and download
#    the MP3 into local Active Storage attached strictly to the voicemail.
# 2. Delete the recording at Telnyx ONLY after local audio storage is confirmed.
# 3. Transcribe via OpenAI audio transcription using VOICE__API_KEY and
#    VOICE__TRANSCRIPTION_MODEL (default: gpt-transcribe). Without a key, keeps
#    transcription_status "pending" quietly without burning attempts so the
#    10-minute sweep catches up automatically once a key is configured.
# 4. Deliver to the agent's conversation once, strictly untrusted, with its text;
#    without it only when every try to write it out failed (Voicemail#deliver_to_agent!).
class TelnyxVoicemailJob < ApplicationJob
  # A webhook tried again and the sweep may both ask for one voicemail: it is transcribed once at a time.
  limits_concurrency key: ->(voicemail) { voicemail }, duration: 10.minutes

  def perform(voicemail)
    return unless save_audio!(voicemail)

    delete_at_telnyx!(voicemail)
    transcribe(voicemail)
    voicemail.deliver_to_agent!
  end

  private
    def save_audio!(voicemail)
      return true if voicemail.audio_saved?

      recording = DurableAssistants::Telnyx::Texml.fetch_recording(voicemail.recording_sid)
      return false unless recording.is_a?(Hash)

      backfill_metadata(voicemail, recording)
      download_url = recording.dig("download_urls", "mp3").presence
      raise DurableAssistants::Telnyx::Texml::Error, "Telnyx recording has no downloadable MP3 URL." unless download_url

      DurableAssistants::Telnyx::Texml.download_audio(download_url) { |file| voicemail.keep_audio(file) }
      raise DurableAssistants::Telnyx::Texml::Error, "Voicemail audio could not be saved locally." unless voicemail.reload.audio_saved?

      true
    end

    def delete_at_telnyx!(voicemail)
      return if voicemail.telnyx_deleted_at?
      return unless voicemail.audio_saved?

      DurableAssistants::Telnyx::Texml.delete_recording(voicemail.recording_sid)
      voicemail.update!(telnyx_deleted_at: Time.current)
    end

    def transcribe(voicemail)
      return if voicemail.transcription_status == "completed"
      if AiGateway.blocks_openai_voice?(voicemail.agent)
        voicemail.update!(transcription_status: "skipped_gateway") unless voicemail.transcription_status == "skipped_gateway"
        return
      end
      return if voicemail.transcription_attempts >= Voicemail::MAX_TRANSCRIPTION_ATTEMPTS

      unless DurableAssistants::Telnyx::Transcriber.configured?
        voicemail.update!(transcription_status: "pending") if voicemail.transcription_status.blank?
        return
      end

      text = voicemail.audio.open do |file|
        DurableAssistants::Telnyx::Transcriber.transcribe(file, filename: "voicemail-#{voicemail.id}.mp3")
      end
      voicemail.update!(
        transcript: text,
        transcription_status: "completed",
        transcription_attempts: voicemail.transcription_attempts + 1
      )
    rescue DurableAssistants::Telnyx::Transcriber::Error => error
      Rails.logger.warn("Voicemail #{voicemail.id} transcription failed: #{error.message}")
      Rails.error.report(error, handled: true, context: { voicemail_id: voicemail.id })
      voicemail.update!(
        transcription_status: "failed",
        transcription_attempts: voicemail.transcription_attempts + 1
      )
    end

    def backfill_metadata(voicemail, recording)
      updates = {}
      if voicemail.duration_seconds.nil? && recording["duration_millis"].present?
        updates[:duration_seconds] = (recording["duration_millis"].to_i / 1000.0).round
      end
      if voicemail.call_session_id.blank? && recording["call_session_id"].present?
        candidate = recording["call_session_id"].to_s.strip
        updates[:call_session_id] = candidate unless Voicemail.find_existing(recording_sid: "", call_session_id: candidate)
      end
      if voicemail.recorded_at.nil? && (stamp = recording["recording_started_at"] || recording["created_at"])
        updates[:recorded_at] = parse_time(stamp)
      end
      voicemail.update!(updates.compact) if updates.compact.any?
    end

    def parse_time(value)
      Time.iso8601(value.to_s) if value.present?
    rescue ArgumentError
      nil
    end
end
