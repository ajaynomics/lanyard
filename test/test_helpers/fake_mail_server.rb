require "socket"

# A mail server on this machine alone, which answers as `mode` says: Net::SMTP and the mailers run for real, and nothing
# leaves. `taken` is each message it accepted, [Message-ID, when], `messages` those in full, and `calls` each connection made to it, when.
class FakeMailServer
  # What it answers, and where.
  OPENING = { greeting: "554 5.7.1 blocked\r\n", busy_greeting: "421 try later\r\n" }.freeze
  REPLIES = { sign_in: [ /\AAUTH/i, "535 5.7.8 no\r\n" ], deferred: [ /\ARCPT/i, "450 later\r\n" ], refused_address: [ /\ARCPT/i, "550 5.1.1 no\r\n" ] }.freeze
  # Lets us in, then goes quiet, or hangs up, before it is given the message.
  STOPS = { quiet_at_sender: /\AMAIL/i, quiet_at_address: /\ARCPT/i, hangs_up_at_address: /\ARCPT/i }.freeze
  # Took the message (or may have), then nothing, or an error, or the line drops.
  TOOK_IT = %i[ no_answer hangs_up_after bad_goodbye ].freeze

  attr_reader :port, :taken, :calls, :messages
  attr_accessor :mode, :wrong_password_of, :dead_address

  def initialize(mode = :takes)
    @mode, @taken, @calls, @messages = mode, [], [], []
    @listener = TCPServer.new("127.0.0.1", 0)
    @port = @listener.addr[1]
    @thread = Thread.new { loop { Thread.new(@listener.accept) { talk(it) } } }
  end

  def stop
    @thread.kill
    @listener.close
  end

  def settings = { address: "127.0.0.1", port: port, user_name: "box@agents.example", password: "synthetic", authentication: :plain, enable_starttls: false,
    open_timeout: 1, read_timeout: 0.3 }

  private
    def talk(socket)
      calls << Time.current
      return if mode == :hangs_up
      return socket.write(OPENING[mode]) if OPENING.key?(mode)
      return sleep(1) if mode == :no_greeting

      socket.write "220 fake\r\n"
      while (line = socket.gets)
        break (sleep(1) unless mode == :hangs_up_at_address) if STOPS[mode]&.match?(line)
        pattern, refusal = REPLIES[mode]
        if pattern&.match?(line) || wrong_password?(line) then socket.write refusal || REPLIES[:sign_in].last
        elsif dead_address && line.match?(/\ARCPT.*<#{Regexp.escape(dead_address)}>/i) then socket.write REPLIES[:refused_address].last
        elsif line.match?(/\AEHLO/i) then socket.write "250-fake\r\n250 AUTH PLAIN\r\n"
        elsif line.match?(/\ADATA/i) then break unless took?(socket)
        elsif line.match?(/\AQUIT/i) then break socket.write(mode == :bad_goodbye ? "421 busy\r\n" : "221 bye\r\n")
        else socket.write "250 ok\r\n"
        end
      end
    rescue SystemCallError, IOError
      nil # the client went first
    ensure
      socket.close
    end

    def wrong_password?(line) = wrong_password_of && line[/\AAUTH PLAIN (\S+)/, 1]&.unpack1("m")&.include?(wrong_password_of)

    def took?(socket)
      socket.write "354 go\r\n"
      message = socket.gets("\r\n.\r\n")
      return socket.write("451 later\r\n") if mode == :deferred_message
      messages << message
      taken << [ message[/^Message-ID: <(.+?)>/i, 1], Time.current ]
      return sleep(1) && false if mode == :no_answer
      return false if mode == :hangs_up_after
      socket.write "250 queued\r\n"
    end
end
