# Accept one North American number, not an arbitrary string containing digits.
class VoiceOffer::CallerNumber < Data.define(:e164, :format)
  NUMBER = /\A(\+?1[ .-]?)?(?:[2-9][0-9]{2}|\([2-9][0-9]{2}\))[ .-]?[2-9][0-9]{2}[ .-]?[0-9]{4}\z/
  SIP = /\Asips?:([+0-9.()\-]+)@([A-Za-z0-9.-]+)(?::([0-9]{1,5}))?(?:;transport=(?:tls|tcp|udp))?\z/i
  HOST_LABEL = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/i
  TEL = /\Atel:([+0-9.()\-]+)\z/i

  def self.from_header(value)
    return unless value.is_a?(String)

    address = value[VoiceOffer::NAME_ADDRESS, 1] || value
    if (sip = SIP.match(address))
      return unless sip[2].bytesize <= 253 && sip[2].split(".", -1).all? { HOST_LABEL.match?(it) }
      return if sip[3] && !sip[3].to_i.in?(1..65_535)

      parse(sip[1])
    else
      parse(address[TEL, 1])
    end
  end

  def self.parse(value)
    return unless value.is_a?(String) && (match = NUMBER.match(value))

    digits = value.delete("+ .()-")
    format = case match[1]
    when nil then :national
    when /\A\+/ then :e164
    else :leading_one
    end
    new(e164: "+1#{digits.last(10)}", format:)
  end
end
