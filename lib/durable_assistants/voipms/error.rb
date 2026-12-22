module DurableAssistants::Voipms
  # Carrier::Error holds the reason, status and diagnostic; voip.ms's own
  # refusals, server failures and transport problems are read here.
  class Error < DurableAssistants::Carrier::Error
    TRANSPORT_DETAILS = {
      EOFError => "connection closed early",
      IOError => "network I/O failed",
      SocketError => "address or DNS lookup failed",
      Errno::ECONNRESET => "connection was reset",
      Errno::EPIPE => "connection pipe broke",
      Errno::ECONNREFUSED => "connection was refused",
      OpenSSL::SSL::SSLError => "TLS failed",
      Net::HTTPBadResponse => "invalid HTTP response",
      Net::HTTPHeaderSyntaxError => "invalid HTTP headers",
      Net::ProtocolError => "HTTP protocol error",
      Zlib::Error => "response decompression failed"
    }.transform_values(&:freeze).freeze
    private_constant :TRANSPORT_DETAILS

    CHECK_BEFORE_RESEND = "Check voip.ms's message log before any manual resend.".freeze

    def self.server_failure(code)
      http_code = Integer(code, 10)
      new("voip.ms returned HTTP #{http_code}. The send failed. #{CHECK_BEFORE_RESEND}", reason: :server_error, http_code: http_code)
    end

    # A status is named when it is a known refusal, or is shaped like one and
    # shares nothing with the credentials sent; the rest of the reply never is.
    def self.response(code, status:, json:, outcome_unknown: false, credentials: [])
      http_code = Integer(code, 10, exception: false)
      http_code = nil unless http_code&.between?(100, 599)
      http = http_code ? "HTTP #{http_code}; " : ""
      status = UNKNOWN_STATUS unless status.is_a?(String) && status.ascii_only? && status.match?(/\A[a-z_]{1,40}\z/) &&
        (KNOWN_REFUSAL_STATUSES.include?(status) || unlike_credentials?(status, credentials))

      if json
        message = "voip.ms refused the request (#{http}#{status})"
        message = "#{message}: texts can't go until tomorrow." if status == LIMIT_REACHED
        new(message, reason: :refused, status: status, http_code: http_code)
      else
        new("voip.ms returned an unreadable response (#{http}#{UNKNOWN_STATUS}). #{VERIFY}", reason: :unreadable_response,
          http_code: http_code, outcome_unknown: outcome_unknown)
      end
    end

    # Compared by letters alone, so an echo with its punctuation changed still matches.
    def self.unlike_credentials?(status, credentials)
      letters = ->(text) { text.to_s.downcase.delete("^a-z") }
      credentials.map(&letters).compact_blank.none? { letters[status].include?(it) || it.include?(letters[status]) }
    end
    private_class_method :unlike_credentials?

    def self.transport(problem, attempted:)
      attempted = false if problem.is_a?(Net::OpenTimeout)
      reason, message = if problem.is_a?(Timeout::Error) || problem.is_a?(Errno::ETIMEDOUT)
        if !attempted
          [ :connect_timeout, "voip.ms timed out opening the connection; the request was not sent." ]
        elsif problem.is_a?(Net::WriteTimeout)
          [ :write_timeout, "voip.ms timed out sending the request. #{VERIFY}" ]
        elsif problem.is_a?(Net::ReadTimeout)
          [ :read_timeout, "voip.ms timed out waiting for a response. #{VERIFY}" ]
        else
          [ :request_timeout, "The request to voip.ms timed out. #{VERIFY}" ]
        end
      else
        detail = TRANSPORT_DETAILS.find { |type, _| problem.is_a?(type) }&.last
        label = [ detail, UNKNOWN_STATUS ].compact.join("; ")
        if attempted
          [ :uncertain_transport, "Could not complete the request to voip.ms (#{label}). #{VERIFY}" ]
        else
          [ :connection_failed, "Could not reach voip.ms (#{label}); the request was not sent." ]
        end
      end

      # Retain the type for diagnosis, never the exception: a socket or vault
      # failure can put provider data in its message or exception chain.
      (reason.end_with?("_timeout") ? TimedOut : self).new(message, reason: reason, source_class: problem.class, outcome_unknown: attempted,
        transport_detail: detail)
    end
  end
end
