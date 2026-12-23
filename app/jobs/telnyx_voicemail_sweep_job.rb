# Every 10 minutes (config/recurring.yml), deliberately global: safety-net sweep
# for Telnyx TeXML voicemails whose recording callback was missed or interrupted.
# Paginates GET /v2/recordings (filtered by TELNYX__TEXML_CONNECTION_ID when set),
# claims any unseen recording left AFTER the assistant received its current number
# (deduplicated on both recording_sid and call_session_id), enqueues
# TelnyxVoicemailJob, and retries pending deletions and deliveries, a voicemail
# still waiting for its text among them (Voicemail#transcription_settled?). Recordings
# for unassigned numbers, prior owners, or missing timestamps stay untouched at Telnyx.
class TelnyxVoicemailSweepJob < ApplicationJob
  def perform
    return unless DurableAssistants::Telnyx::Texml.configured?

    retry_incomplete
    sweep_telnyx
  end

  private
    def retry_incomplete
      scope = Voicemail.pending_telnyx_deletion.or(Voicemail.pending_delivery) # tenancy-ok: deliberately global sweep finishing interrupted voicemails
      scope.find_each { TelnyxVoicemailJob.perform_later(it) }
    end

    def sweep_telnyx
      DurableAssistants::Telnyx::Texml.list_recordings.each do |item|
        next unless item["status"].to_s == "completed"

        recording_sid = item["id"].to_s.strip
        next unless recording_sid.match?(DurableAssistants::Telnyx::Texml::ID)

        to = DurableAssistants::Telnyx::Texml.local_number(item["to"])
        next if to.blank?

        agent = Agent.find_by(phone_number: to) # tenancy-ok: a number belongs to one agent install-wide
        # Unassigned number: leave the recording at Telnyx untouched.
        next unless agent&.conversation

        # Pre-assignment, prior-owner (recycled number), or missing/unparseable timestamp:
        # leave untouched at Telnyx (never fetch, store, deliver, or delete).
        recorded_at = parse_time(item["recording_started_at"]) || parse_time(item["created_at"])
        next unless Voicemail.eligible_for?(agent, recorded_at)

        call_session_id = item["call_session_id"].to_s.strip.presence
        next if Voicemail.find_existing(recording_sid:, call_session_id:)

        voicemail, created = Voicemail.claim(
          agent:,
          recording_sid:,
          call_session_id:,
          from_number: DurableAssistants::Telnyx::Texml.local_number(item["from"]) || item["from"].to_s.strip.presence,
          duration_seconds: item["duration_millis"] ? (item["duration_millis"].to_i / 1000.0).round : nil,
          recorded_at:
        )
        TelnyxVoicemailJob.perform_later(voicemail) if voicemail && created
      end
    end

    def parse_time(value)
      Time.iso8601(value.to_s) if value.present?
    rescue ArgumentError
      nil
    end
end
