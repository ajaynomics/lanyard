require "socket"
require "openssl"

# A mail server that takes the connection and then hangs, on the loopback,
# for what a send waits on over IMAP (DurableAssistants::Email.connect). It
# goes silent at one of three points: before TLS, after TLS but before its
# greeting, or after greeting, reading each command and answering none.
# Its certificate is for the account's own incoming server's name, from an
# authority only the test trusts, so TLS is checked as in production; only
# that name's address is the loopback's. The time limits are cut to a
# second each so the tests stay fast. A connect to that name that is refused
# fails the test, saying what the server was doing then (#764).
module HungImapTestHelper
  STOPS = %i[ before_tls before_greeting after_greeting ].freeze

  class HungImap
    attr_reader :port, :trust

    def initialize(name, stop)
      @stop, @clients, @accepted = stop, Queue.new, 0
      key = OpenSSL::PKey::RSA.new(2048)
      certificate = OpenSSL::X509::Certificate.new.tap do |cert|
        cert.version, cert.serial, cert.public_key = 2, 1, key.public_key
        cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=#{name}")
        cert.not_before, cert.not_after = 1.hour.ago, 1.hour.from_now
        cert.add_extension(OpenSSL::X509::ExtensionFactory.new(cert, cert).create_extension("subjectAltName", "DNS:#{name}"))
        cert.sign(key, OpenSSL::Digest.new("SHA256"))
      end
      @trust = OpenSSL::X509::Store.new.tap { it.add_cert(certificate) }
      @context = OpenSSL::SSL::SSLContext.new.tap { it.cert, it.key = certificate, key }
      @tcp = TCPServer.new("127.0.0.1", 0)
      @port = @tcp.addr[1]
      @thread = Thread.new { loop { serve(@tcp.accept); @accepted += 1 } }
    end

    # What it was doing, for a connect to it that was refused.
    def state
      listening = !@tcp.closed? && @tcp.getsockopt(:SOCKET, :ACCEPTCONN).bool
      "listening: #{listening ? "yes" : "no"}, its accept thread alive: #{@thread.alive? ? "yes" : "no"}, connections accepted: #{@accepted}"
    end

    def stop
      @thread.kill
      @tcp.close
      @clients.close
      while (client = @clients.pop) do client.close end
    end

    private
      def serve(socket)
        @clients << socket
        Thread.new do
          next if @stop == :before_tls
          tls = OpenSSL::SSL::SSLSocket.new(socket, @context).tap(&:accept)
          next if @stop == :before_greeting
          tls.write "* OK ready\r\n"
          nil while tls.gets
        rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
          nil
        end
      end
  end

  # Socket.tcp for `name` reaches `server` on the loopback until #restore,
  # for this helper and ImapServerTestHelper alike. Each connect to that name
  # that is refused is kept, with what the server was doing then (HungImap#state).
  class Loopback
    attr_reader :refused

    def initialize(name, server)
      @tcp, @refused = Socket.method(:tcp), []
      tcp, refused = @tcp, @refused
      Socket.define_singleton_method(:tcp) do |host, port, *rest, **options|
        tcp.call(host == name ? "127.0.0.1" : host, port, *rest, **options)
      rescue Errno::ECONNREFUSED
        refused << "A connect to #{host}:#{port} was refused; the hung server on port #{server.port} was #{server.state}" if host == name
        raise
      end
    end

    def restore = Socket.define_singleton_method(:tcp, @tcp)
  end

  # Runs the block against a hung server answering for `name` on `port`,
  # with Net::IMAP's own `new` restored, and returns what it returned. The
  # caller checks which limit fired, not the wall clock: a busy host is slow,
  # and a real hang still fails at the job's own timeout.
  # A refused connect to `name` fails it after the block, with what the
  # server was doing as it was refused (HungImap#state).
  def against_hung_imap(name, stop, original_new:)
    server = HungImap.new(name, stop)
    Net::IMAP.define_singleton_method(:new, original_new)
    saved_ssl, DurableAssistants::Email.ssl = DurableAssistants::Email.ssl, { cert_store: server.trust }
    loopback = Loopback.new(name, server)
    value = stub_const(DurableAssistants::Email, :OPEN_TIMEOUT, 1) do
      stub_const(DurableAssistants::Email, :READ_TIMEOUT, 1) do
        yield server
      end
    end
    flunk loopback.refused.first if loopback.refused.any?
    value
  ensure
    loopback&.restore
    DurableAssistants::Email.ssl = saved_ssl if server
    server&.stop
  end
end
