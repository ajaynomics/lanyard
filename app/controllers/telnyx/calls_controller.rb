# Telnyx posts inbound TeXML voice calls here and posts completed recordings to
# #hangup (the <Record action="..."> target so Telnyx never loops the script).
# Every request is verified with Telnyx's Ed25519 signature over the exact raw
# form body within five minutes; invalid/missing/stale signatures get 403.
module Telnyx
  class CallsController < ActionController::API
    wrap_parameters false
    rate_limit to: 600, within: 1.minute, name: "address"

    HOURLY_CALL_LIMIT = 20
    HOURLY_WINDOW = 1.hour

    def create
      fields = verified_fields
      return head :forbidden unless fields

      to = DurableAssistants::Telnyx::Texml.local_number(fields["To"])
      agent = Agent.find_by(phone_number: to) if to.present? # tenancy-ok: a number belongs to one agent install-wide
      unless agent&.conversation && within_number_limit?(to)
        return render xml: DurableAssistants::Telnyx::Texml.hangup_xml, status: :ok
      end

      render xml: DurableAssistants::Telnyx::Texml.record_xml(
        greeting: DurableAssistants::Telnyx::Texml.greeting_for(agent),
        action_url: telnyx_calls_hangup_url,
        status_callback_url: telnyx_recordings_url
      ), status: :ok
    end

    def hangup
      return head :forbidden unless verified_fields

      render xml: DurableAssistants::Telnyx::Texml.hangup_xml, status: :ok
    end

    private
      def verified_fields
        DurableAssistants::Telnyx::Texml.verified_form(
          request.raw_post,
          signature: request.headers["Telnyx-Signature-Ed25519"],
          timestamp: request.headers["Telnyx-Timestamp"]
        )
      end

      # Per-number hourly cap against abuse/cost spikes; uses the controller cache store
      # (Solid Cache in production, memory store in test) after signature verification.
      def within_number_limit?(number)
        bucket = Time.current.to_i / HOURLY_WINDOW.to_i
        key = "telnyx_voicemail_calls:#{number}:#{bucket}"
        count = self.class.cache_store.increment(key, 1, expires_in: HOURLY_WINDOW)
        count.nil? || count <= HOURLY_CALL_LIMIT
      end

      def process_action(...)
        # Form fields (From, To, RecordingUrl) are read only after signature check and never logged.
        request.request_parameters = {}
        super
      end
  end
end
