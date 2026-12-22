# A file a connector's answer links to (Tool::Mcp::FoundFile), fetched only
# from the connector's own origin: the same scheme, host and port as its
# address. A link is the server's to write, so one elsewhere could aim this
# app, and the connector's credentials, at anything it can reach; any other
# address is refused before a request is made. No redirect is followed, and
# outside development the address is pinned to a public one, as every
# request a connector makes is (McpServer::Address).
class McpServer::LinkedFile
  # Seconds for the whole download, from the address lookup to the last byte.
  # Rails answers the sidecar's request (Sidecar::FilesController) only once
  # the file is whole, and the sidecar gives up after FILE_IDLE_MS
  # (agent/server.mjs, 60 s) with no answer: a download still going then is
  # lost anyway. This stops it first, says why, and frees the request.
  DEADLINE = 50

  # A server still sending when DEADLINE passes. An Unreachable, so the sidecar
  # hears it as the connector's (Sidecar::FilesController).
  class TooSlow < McpServer::Unreachable; end

  def self.same_origin?(server, link)
    own, link = URI(server.url.to_s), URI(link.to_s)
    link.is_a?(URI::HTTP) && own.is_a?(URI::HTTP) && link.host.present? &&
      [ own.scheme, own.host.downcase, own.port ] == [ link.scheme, link.host.downcase, link.port ]
  rescue URI::InvalidURIError
    false
  end

  def initialize(server, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
    @server, @clock = server, clock
  end

  # Its bytes, in a Tempfile for the sidecar to save (Sidecar::FilesController).
  # No size limit: DEADLINE bounds the whole, and each wait is McpServer::TIMEOUT
  # or what is left of it, whichever is less.
  def download(link)
    raise McpServer::SignInNeeded if @server.gmail_grant? || (@server.google == :gmail && @server.reload.gmail_grant?)

    raise McpServer::Unreachable, "#{@server} linked a file away from its own address, so it wasn't fetched." unless self.class.same_origin?(@server, link)
    ends = @clock.call + DEADLINE
    uri = URI(link)
    # No proxy (nil): through one from the environment, the pinned address below would never be used.
    http = Net::HTTP.new(uri.host, uri.port, nil)
    http.use_ssl = uri.scheme == "https"
    http.ipaddr = McpServer::Address.public_address(uri.host) if @server.pinned?
    http.open_timeout = http.read_timeout = http.write_timeout = left(ends)
    http.max_retries = 0
    file = Tempfile.new("connector-file", binmode: true)
    http.start do
      http.read_timeout = http.write_timeout = left(ends)
      http.request(Net::HTTP::Get.new(uri.request_uri, headers)) do |response|
        raise McpServer::Unreachable, "#{@server} refused the file (#{response.code})." unless response.is_a?(Net::HTTPSuccess)
        response.read_body do |chunk|
          file.write(chunk)
          http.read_timeout = left(ends)
        end
      end
    end
    whole = file.tap(&:flush).tap(&:rewind)
  rescue SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, IOError, McpServer::Address::Refused => failure
    # A wait cut to what was left of DEADLINE ran out: the deadline's, not the server's address.
    raise too_slow if ends && @clock.call >= ends
    raise McpServer::Unreachable, "Could not reach #{@server}: #{failure.class.name.demodulize}"
  ensure
    file&.close! unless whole
  end

  private
    # Seconds left before `ends`, at most McpServer::TIMEOUT; none left raises TooSlow.
    def left(ends)
      (ends - @clock.call).then { it.positive? ? [ it, McpServer::TIMEOUT ].min : raise(too_slow) }
    end

    def too_slow = TooSlow.new("#{@server} was still sending the file after #{DEADLINE} seconds, so it was stopped.")

    # The connector's own: its headers and pasted key, or its sign-in's token.
    def headers
      token = @server.oauth_tokens&.dig("access_token") unless @server.authorized_by_header?
      @server.request_headers.merge(token ? { "Authorization" => "Bearer #{token}" } : {})
    end
end
