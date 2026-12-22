# Mail signed as its sender's own server would sign it (DKIM, RFC 6376,
# relaxed/relaxed, rsa-sha256), with keys made in the test, and DNS answered
# only through Resolv::DNS here: each signer's key and its DMARC record, or
# no answer in time. For MailAuthentication::Dkim; no network.
module DkimTestHelper
  DKIM_SELECTOR = "s2026"
  DKIM_KEY = OpenSSL::PKey::RSA.new(2048)

  # `raw` with a DKIM-Signature by `domain` over the named headers' last
  # instances and the whole body (all but its last 6 bytes, with `length`), expiring at `expires` (x=) if given.
  def dkim_signed(raw, domain:, headers: %w[ from to subject date message-id ], key: DKIM_KEY, length: false, expires: nil)
    raw = raw.gsub(/\r?\n/, "\r\n")
    head, body = raw.split("\r\n\r\n", 2)
    fields = head.split(/\r\n(?![ \t])/)
    canonical_body = dkim_relaxed_body(body.to_s)
    tags = { "v" => "1", "a" => "rsa-sha256", "c" => "relaxed/relaxed", "d" => domain, "s" => DKIM_SELECTOR, "h" => headers.join(":"),
      "bh" => Base64.strict_encode64(OpenSSL::Digest::SHA256.digest(canonical_body)), ("l" if length) => (canonical_body.bytesize - 6).to_s,
      ("t" if expires) => expires&.-(1.hour)&.to_i&.to_s, ("x" if expires) => expires&.to_i&.to_s }.compact
    unsigned = "DKIM-Signature: #{tags.map { "#{it[0]}=#{it[1]}" }.join("; ")}; b="
    signing = headers.filter_map { |name| fields.reverse.find { it.split(":", 2).first.strip.casecmp?(name) } }
      .map { "#{dkim_relaxed_header(it)}\r\n" }.join + dkim_relaxed_header(unsigned)
    "#{unsigned}#{Base64.strict_encode64(key.sign(OpenSSL::Digest::SHA256.new, signing))}\r\n#{raw}"
  end

  # DNS for these signers' keys, and DMARC for each of `dmarc` (their domains unless said); `failing` answers nothing in time.
  def answer_dns(keys, dmarc: keys.keys, failing: false)
    records = keys.to_h { |domain, key| [ "#{DKIM_SELECTOR}._domainkey.#{domain}", "v=DKIM1; k=rsa; p=#{Base64.strict_encode64(key.public_key.to_der)}" ] }
    records.merge!(Array(dmarc).to_h { [ "_dmarc.#{it}", "v=DMARC1; p=none" ] })
    answer_txt(records, failing:)
  end

  # DNS that answers these TXT records, name to value, and nothing else; `failing` answers nothing in time.
  def answer_txt(records, failing: false)
    resolver = Object.new
    resolver.define_singleton_method(:timeouts=) { |_| }
    resolver.define_singleton_method(:close) { }
    resolver.define_singleton_method(:getresources) do |name, _type|
      raise Resolv::ResolvTimeout if failing
      Array(records[name.to_s]).map { Resolv::DNS::Resource::IN::TXT.new(it) }
    end
    @resolv_new ||= Resolv::DNS.method(:new)
    @resolv_open ||= Resolv::DNS.method(:open)
    Resolv::DNS.define_singleton_method(:new) { |*| resolver }
    Resolv::DNS.define_singleton_method(:open) { |*, &block| block ? block.call(resolver) : resolver }
  end

  def restore_dns
    return unless @resolv_new
    Resolv::DNS.define_singleton_method(:new, @resolv_new)
    Resolv::DNS.define_singleton_method(:open, @resolv_open)
    @resolv_new = @resolv_open = nil
  end

  private
    def dkim_relaxed_body(body) = body.gsub(/[ \t]+\r\n/, "\r\n").gsub(/[ \t]+/, " ").sub(/(\r\n)*\z/, "").then { it.empty? ? "" : "#{it}\r\n" }
    def dkim_relaxed_header(field) = field.sub(/\A([^:]+):\s*/) { "#{$1.strip.downcase}:" }.gsub(/\r\n(?=[ \t])/, "").gsub(/[ \t]+/, " ").strip
end
