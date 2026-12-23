# Telnyx posts completed/absent TeXML recording callbacks here. Verified with
# Ed25519 over the exact raw form body; invalid/missing/stale signatures get 403.
# Never logs or persists RecordingUrl — TelnyxVoicemailJob fetches fresh download
# URLs from Telnyx by RecordingSid.
module Telnyx
  class RecordingsController < ActionController::API
    wrap_parameters false
    rate_limit to: 600, within: 1.minute, name: "address"

    def create
      fields = DurableAssistants::Telnyx::Texml.verified_form(
        request.raw_post,
        signature: request.headers["Telnyx-Signature-Ed25519"],
        timestamp: request.headers["Telnyx-Timestamp"]
      )
      return head :forbidden unless fields

      receive(fields) if fields["RecordingStatus"].to_s.downcase == "completed"
      head :ok
    end

    private
      def receive(fields)
        recording_sid = fields["RecordingSid"].to_s.strip
        return unless recording_sid.match?(DurableAssistants::Telnyx::Texml::ID)

        to = DurableAssistants::Telnyx::Texml.local_number(fields["To"])
        return if to.blank?

        agent = Agent.find_by(phone_number: to) # tenancy-ok: a number belongs to one agent install-wide
        return unless agent&.conversation

        recorded_at = parse_time(fields["RecordingStartTime"])
        return if fields["RecordingStartTime"].present? && !Voicemail.eligible_for?(agent, recorded_at)

        voicemail, created = Voicemail.claim(
          agent:,
          recording_sid:,
          call_session_id: fields["CallSessionId"].to_s.strip.presence,
          call_sid: fields["CallSid"].to_s.strip.presence,
          from_number: DurableAssistants::Telnyx::Texml.local_number(fields["From"]) || fields["From"].to_s.strip.presence,
          duration_seconds: Integer(fields["RecordingDuration"].to_s, 10, exception: false),
          recorded_at: recorded_at || Time.current
        )
        return unless voicemail

        TelnyxVoicemailJob.perform_later(voicemail) if created || !voicemail.delivered_at? || !voicemail.telnyx_deleted_at?
      end

      def parse_time(value)
        Time.iso8601(value.to_s) if value.present?
      rescue ArgumentError
        nil
      end

      def process_action(...)
        # RecordingUrl is a publicly open signed S3 link; never parse or log form parameters.
        request.request_parameters = {}
        super
      end
  end
end
