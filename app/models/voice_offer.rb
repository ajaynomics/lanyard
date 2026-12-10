require "base64"
require "openssl"

# A signed OpenAI event authenticates delivery, not the person calling.
class VoiceOffer
  MAX_BYTES = 32.kilobytes
  OFFER_AGE = 30.seconds
  OFFER_CLOCK_SKEW = 5.seconds
  ID = /\A[A-Za-z0-9_-]{1,128}\z/
  NAME_ADDRESS = /\A(?:"[^"\\\r\n]*" ?|[A-Za-z0-9 ._-]*)<([^<>]+)>(?:;tag=[A-Za-z0-9_.!%*+\`'~-]+)?\z/

  def initialize(body, headers)
    @body, @id, @timestamp, @signature = body, headers["webhook-id"], headers["webhook-timestamp"], headers["webhook-signature"]
  end

  def signed_with?(secret)
    return false unless @body.bytesize <= MAX_BYTES && ID.match?(@id.to_s) && /\A[0-9]{1,12}\z/.match?(@timestamp.to_s)
    return false if (Time.current.to_i - @timestamp.to_i).abs > 5.minutes
    return false unless @signature.present? && @signature.bytesize <= 512 && secret.to_s.start_with?("whsec_")

    key = Base64.strict_decode64(secret.delete_prefix("whsec_"))
    return false if key.empty?
    expected = "v1,#{OpenSSL::HMAC.base64digest("SHA256", key, "#{@id}.#{@timestamp}.#{@body}")}"
    @signature.split.any? { |value| ActiveSupport::SecurityUtils.secure_compare(value, expected) }
  rescue ArgumentError
    false
  end

  # Its IDs, from a well-formed GPT-Live SIP offer ("Telephony and SIP":
  # live.transport.incoming, data.type "sip", data.session_id). Any caller may
  # reach the agent, and the gateway checks which number was called. Nil when
  # it isn't one; #refusal names the check.
  def identity
    event = JSON.parse(@body, max_nesting: 12, allow_duplicate_key: false)
    @refusal = check(event)
    return if @refusal

    @created_at = event.fetch("created_at")
    { delivery_id: @id, event_id: event["id"], session_id: event.dig("data", "session_id"), body_digest: Digest::SHA256.hexdigest(@body) }
  rescue JSON::ParserError
    @refusal = "body is not JSON"
    nil
  end

  def timing(now: Time.current)
    age = now.to_f - @created_at
    return :stale if age > OFFER_AGE
    return :future if age < -OFFER_CLOCK_SKEW

    :current
  end

  # Which check an offer failed, by name only: never a value or a header.
  attr_reader :refusal

  def calling_numbers = caller_assertion.calling_numbers

  def caller_assertion_digest(secret:, target:) = caller_assertion.nonce_digest(secret:, target:)

  private
    def caller_assertion = (@caller_assertion ||= CallerAssertion.new(raw_sip_headers))

    def raw_sip_headers
      JSON.parse(@body).dig("data", "sip_headers")
    rescue JSON::ParserError, TypeError
      nil
    end

    def check(event)
      return "event is not an object" unless event.is_a?(Hash)
      return "type is not live.transport.incoming" unless event["type"] == "live.transport.incoming"
      created_at = event["created_at"]
      return "created_at is not a number" unless created_at.is_a?(Numeric)
      return "created_at is not a valid time" unless created_at.finite? && created_at >= 0
      return "event id is missing or malformed" unless event["id"].is_a?(String) && ID.match?(event["id"])
      data = event["data"]
      return "data is not an object" unless data.is_a?(Hash)
      return "data.type is not sip" unless data["type"] == "sip"
      "data.session_id is missing or malformed" unless data["session_id"].is_a?(String) && DurableAssistants::Live::SESSION.match?(data["session_id"])
    end
end
