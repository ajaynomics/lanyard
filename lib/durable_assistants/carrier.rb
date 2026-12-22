module DurableAssistants
  # What a phone carrier (voip.ms, Telnyx) raises, so a caller of
  # Agent#text rescues one pair whichever carrier its number is on
  # (Agent#carrier). No client methods live here.
  module Carrier
    # Whether this install can text through either carrier (voip.ms, or Telnyx with a pool number).
    def self.configured? = Voipms.configured? || (Telnyx.configured? && Telnyx.pool.any?)

    class Error < StandardError
      UNKNOWN_STATUS = "unrecognised status".freeze
      VERIFY = "Check the current settings before trying again.".freeze
      # A carrier's daily sending cap: retrying today cannot succeed.
      LIMIT_REACHED = "limit_reached".freeze

      attr_reader :reason, :status, :http_code, :source_class, :sent_parts

      def initialize(message, reason: :validation, status: UNKNOWN_STATUS, http_code: nil, source_class: nil,
                     outcome_unknown: false, transport_detail: nil, sent_parts: 0)
        super(message)
        @reason, @status, @http_code, @source_class = reason, status, http_code, source_class
        @outcome_unknown, @transport_detail, @sent_parts = outcome_unknown, transport_detail, sent_parts
      end

      def outcome_unknown? = @outcome_unknown
      def exhausted? = reason == :refused && status == LIMIT_REACHED
      def partial? = @sent_parts.positive?

      def after_sent(count)
        self.class.new(message, reason:, status:, http_code:, source_class:,
          outcome_unknown: @outcome_unknown, transport_detail: @transport_detail, sent_parts: count)
      end

      # A readback can fail before it sends its own request. Do not turn that
      # into advice to retry, or a claim that the earlier text was not sent.
      def diagnostic
        case reason
        when :connect_timeout then "timed out opening the connection"
        when :write_timeout then "timed out sending the request"
        when :read_timeout then "timed out waiting for a response"
        when :request_timeout then "request timed out"
        when :refused, :unreadable_response, :server_error
          kind = { refused: "refused", unreadable_response: "unreadable response", server_error: "server error" }.fetch(reason)
          "#{kind} (#{[ ("HTTP #{http_code}" if http_code), status ].compact.join('; ')})"
        when :credential_origin, :credentials_missing, :credentials_unavailable then "could not use the configured sign-in"
        else @transport_detail ? "#{@transport_detail} (#{UNKNOWN_STATUS})" : UNKNOWN_STATUS
        end
      end
    end

    # A send that may have gone stays separate from an Error. Its caller may
    # look for the text but must never submit it again.
    class Unconfirmed < StandardError
      def initialize(attempt:, readback: nil)
        super("Delivery is unknown. Send: #{attempt.diagnostic}. Readback: #{readback&.diagnostic || 'no matching text was listed'}.")
      end
    end
  end
end
