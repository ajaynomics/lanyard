# Whether mail proves its own sender (RFC 6376, DMARC alignment): a DKIM
# signature that verifies, by a domain aligned (same organizational domain,
# PublicSuffix) with its one From, covering the From and a To or Cc that names
# one of `addresses`, over the whole body, where the From's domain publishes a
# DMARC record. For a receiving server that stamps no Authentication-Results;
# X-DKIM and DKIMCheck lines are anyone's to write and count for nothing.
# rsa-sha256 only. Any doubt, or a DNS answer not back within TIMEOUT, is no.
# DNS is asked here, so it runs only where mail is received, in a job.
class MailAuthentication::Dkim
  TIMEOUT = 2 # seconds for each DNS answer
  FIELD_END = /\r\n(?![ \t])/

  def initialize(mail, addresses:)
    @mail, @addresses = mail, addresses.compact.map(&:downcase)
  end

  def verified?
    domain = from_domain or return false
    dmarc?(domain) && signatures.any? { verifies?(it, domain) }
  rescue StandardError => error
    Rails.error.report(RuntimeError.new("DKIM verification failed (#{error.class.name})"), handled: true)
    false
  end

  private
    def raw = @raw ||= @mail.raw_source.to_s.b.gsub(/\r?\n/, "\r\n")
    def header_block = raw.split("\r\n\r\n", 2).first.to_s
    def body = raw.split("\r\n\r\n", 2)[1].to_s
    def fields = @fields ||= header_block.split(FIELD_END).map { it.split(":", 2) }.select { it.size == 2 }
    def named(name) = fields.select { it.first.strip.casecmp?(name) }

    def from_domain
      return unless named("From").one? && Array(@mail.from).one?
      Mail::Address.new(@mail.from.first).domain&.downcase
    end

    def organizational(domain) = PublicSuffix.domain(domain, ignore_private: true)

    def dmarc?(domain)
      [ domain, organizational(domain) ].uniq.any? { txt("_dmarc.#{it}").any? { it.match?(/\Av=DMARC1\s*(;|\z)/i) } }
    end

    def signatures = named("DKIM-Signature").map { |name, value| [ "#{name}:#{value}", tags(value) ] }

    def tags(value) = value.split(";").filter_map { it.strip.split("=", 2) if it.include?("=") }.to_h { [ it[0].strip, it[1].gsub(/\s+/, "") ] }

    def verifies?((field, tags), domain)
      signed = tags["h"].to_s.downcase.split(":")
      covered = covered(signed)
      return false unless tags["v"] == "1" && tags["a"] == "rsa-sha256" && !tags.key?("l") && signed.include?("from") &&
        tags["d"].present? && organizational(tags["d"].downcase) == organizational(domain) && names_an_address?(covered)
      return false if expired?(tags)
      header_canon, body_canon = tags.fetch("c", "simple/simple").split("/").then { [ it[0], it[1] || "simple" ] }
      return false unless [ header_canon, body_canon ].all? { it.in?(%w[ simple relaxed ]) }
      return false unless Base64.strict_encode64(OpenSSL::Digest::SHA256.digest(canonical_body(body_canon))) == tags["bh"]

      key = public_key(tags["s"], tags["d"]) or return false
      key.verify(OpenSSL::Digest::SHA256.new, Base64.decode64(tags["b"].to_s), signed_data(field, covered, header_canon))
    end

    # A signature with an x= past, or one that isn't a whole number of seconds, is no (RFC 6376 3.5).
    def expired?(tags) = tags.key?("x") && !(tags["x"].match?(/\A\d+\z/) && Time.at(tags["x"].to_i) > Time.current)

    # The header fields the signature covers, in h= order: for each name, the
    # bottom-most instance not already taken (RFC 6376 5.4.2). Another instance,
    # above it, is nobody's word, so nothing else is read as signed.
    def covered(signed)
      remaining = fields.dup
      signed.filter_map do |name|
        index = remaining.rindex { it.first.strip.casecmp?(name) } or next
        remaining.delete_at(index)
      end
    end

    # A To or Cc it covers names one of these addresses: mail of hers sent to another agent can't be sent on here.
    def names_an_address?(covered)
      covered.select { it.first.strip.downcase.in?(%w[ to cc ]) }
        .flat_map { Mail::AddressList.new(it.last.strip).addresses.map { |address| address.address.to_s.downcase } }.intersect?(@addresses)
    end

    def signed_data(field, covered, canon)
      covered.map { canonical_header(it.join(":"), canon) + "\r\n" }.join + canonical_header(field.sub(/(\bb=)[^;]*/) { $1 }, canon)
    end

    def canonical_header(field, canon)
      return field if canon == "simple"
      name, value = field.split(":", 2)
      "#{name.strip.downcase}:#{value.gsub(/\r\n(?=[ \t])/, "").gsub(/[ \t]+/, " ").strip}"
    end

    def canonical_body(canon)
      text = body
      text = text.gsub(/[ \t]+\r\n/, "\r\n").gsub(/[ \t]+/, " ") if canon == "relaxed"
      text = text.sub(/(\r\n)*\z/, "")
      text.empty? ? (canon == "relaxed" ? "" : "\r\n") : "#{text}\r\n"
    end

    def public_key(selector, domain)
      record = txt("#{selector}._domainkey.#{domain}").first or return
      tags = tags(record)
      return if tags["p"].blank? || tags.fetch("k", "rsa") != "rsa"
      OpenSSL::PKey::RSA.new(Base64.decode64(tags["p"]))
    end

    def txt(name)
      Resolv::DNS.open do |dns|
        dns.timeouts = TIMEOUT
        dns.getresources(name, Resolv::DNS::Resource::IN::TXT).map { it.strings.join }
      end
    end
end
