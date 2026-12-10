require "openssl"

# The provider signs the offer, not the caller's identity. Only this separate
# gateway signature can bind the caller and target to the offer's SIP dialog.
class VoiceOffer::CallerAssertion
  FORMAT = /\Av1\.([1-9][0-9]{0,11})\.([a-f0-9]{32})\.([a-f0-9]{64})\z/
  SECRET = /\A[a-f0-9]{64}\z/
  CALL_ID = /\A[A-Za-z0-9_.+@-]{1,255}\z/
  NAME = /\A[A-Za-z0-9_.!%*+\`'~-]+\z/
  ADDRESS = /\Asips?:([A-Za-z0-9_+\-]+)@[A-Za-z0-9.-]+(?::[0-9]{1,5})?(?:;transport=(?:tls|tcp|udp))?\z/i

  def initialize(headers)
    @headers = headers
  end

  # Keep one slot per header so malformed and duplicate fields cannot vanish.
  def calling_numbers
    @calling_numbers ||= Array(@headers).grep(Hash).select { |header| header["name"].to_s.downcase.in?(%w[ from f ]) }
      .map { |header| VoiceOffer::CallerNumber.from_header(header["value"]) }
  end

  def nonce_digest(secret:, target:)
    return unless secret.is_a?(String) && SECRET.match?(secret)
    return unless @headers.is_a?(Array) && @headers.all? { |header| header.is_a?(Hash) && header["name"].is_a?(String) && NAME.match?(header["name"]) }
    return unless values("privacy").in?([ [], [ "none" ] ])

    call_id = one("call-id", "i")
    return unless CALL_ID.match?(call_id) && target == user_in(one("to", "t"))

    caller = calling_numbers.first if calling_numbers.one?
    return unless caller

    stamp, nonce, signature = FORMAT.match(one("x-durable-caller"))&.captures
    return unless stamp && (Time.current.to_i - stamp.to_i).in?(-5..60)

    input = [ "durable-caller-v1", stamp, nonce, call_id, target, caller.e164 ].join("\n")
    expected = OpenSSL::HMAC.hexdigest("SHA256", [ secret ].pack("H*"), input)
    Digest::SHA256.hexdigest(nonce) if ActiveSupport::SecurityUtils.secure_compare(signature, expected)
  end

  private
    def values(*names)
      @headers.select { |header| names.include?(header["name"].downcase) }.map { |header| header["value"] }
    end

    def one(*names)
      fields = values(*names)
      fields.first if fields.one? && fields.first.is_a?(String)
    end

    def user_in(value)
      ADDRESS.match(value&.[](VoiceOffer::NAME_ADDRESS, 1) || value)&.[](1)
    end
end
