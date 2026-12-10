# A short signed token for a link sent to be opened by one person, for a while, and short enough to text whole:
# a record's id and the token's expiry in base 36, then an HMAC-SHA256 of both and its purpose in base 62.
# The purpose says what it is for and whom (Tool::ScreenLink, Tool::LinkToConnect); nothing is kept for it.
# A signed id was over 200 characters, past what one SMS holds.
module SignedToken
  DIGITS = [ *"0".."9", *"A".."Z", *"a".."z" ].join.freeze
  # 62**22 > 2**130. A link made before tokens were cut to it carries all 43 (62**43 > 2**256), of the same HMAC.
  SIGNATURE_LENGTH = 22
  WHOLE_SIGNATURE = 43
  FORMAT = /\A([0-9a-z]+)-([0-9a-z]+)-([0-9A-Za-z]{#{SIGNATURE_LENGTH}}|[0-9A-Za-z]{#{WHOLE_SIGNATURE}})\z/
  # The key screen links were first signed with, so one sent just before this still opens.
  KEY = "screen_link"

  def self.generate(purpose, id, expires_in:)
    id, expiry = id.to_s(36), expires_in.from_now.to_i.to_s(36)
    "#{id}-#{expiry}-#{signature(purpose, id, expiry).first(SIGNATURE_LENGTH)}"
  end

  # The id `token` was made for under `purpose`, while it lasts; nil for any other, later or changed.
  def self.verify(token, purpose)
    id, expires_at = read(token, purpose)
    id if expires_at&.future?
  end

  # The id `token` was made for under `purpose` and when it lapses, lapsed or not, for a page that says whose a lapsed
  # link was; nil for one changed or made for another purpose.
  def self.read(token, purpose)
    id, expiry, signed = FORMAT.match(token.to_s)&.captures
    return unless signed && ActiveSupport::SecurityUtils.secure_compare(signed, signature(purpose, id, expiry).first(signed.length))
    [ id.to_i(36), Time.at(expiry.to_i(36)) ]
  end

  # The id `token` names, unchecked: only to find whom to check it for.
  def self.id(token) = FORMAT.match(token.to_s)&.captures&.first&.to_i(36)

  def self.signature(purpose, id, expiry)
    number = OpenSSL::HMAC.hexdigest("SHA256", Rails.application.key_generator.generate_key(KEY), [ purpose, id, expiry ].join("\n")).to_i(16)
    Array.new(WHOLE_SIGNATURE) { number, digit = number.divmod(62); DIGITS[digit] }.join
  end
  private_class_method :signature
end
