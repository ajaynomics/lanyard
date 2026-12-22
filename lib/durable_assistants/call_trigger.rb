require "net/http"

module DurableAssistants
  # The voice gateway's call trigger (docs/phone.md): one POST of the number's
  # digits, the workspace's line to call from, the call's purpose and its key
  # as JSON ({"number":"442071838750","line":"16135550100","purpose":"...","call":"..."}),
  # with a bearer
  # token in the Authorization header. The gateway posts the call's
  # transcript back with the same bearer (VoiceCallTranscriptsController).
  # Its URL is a private address the operator sets (VOICE__CALL_TRIGGER_URL),
  # so it is not checked as a connector's is (McpServer::Address), which would
  # refuse it. Never retried: a second POST could ring the phone again.
  module CallTrigger
    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 45 # seconds; the gateway answers once the carrier does, or gives up
    # The connection was never made, so nothing rang.
    NOT_SENT = [ Net::OpenTimeout, SocketError, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH ].freeze
    # The request may have reached the gateway: whether it rang is unknown.
    MAYBE = [ Timeout::Error, SystemCallError, IOError, Net::HTTPBadResponse ].freeze

    # The gateway accepts one URL-safe token; anything else is no token.
    TOKEN = /\A[A-Za-z0-9_-]{1,256}\z/

    # What the gateway said: its status, and whether a transcript will follow.
    # A line whose answered call the gateway hands to the install's own voice
    # agent, live (VoiceWebhooksController), has no transcript to post back:
    # the gateway says so with a "Transcript: none" header.
    Answer = Data.define(:status, :transcript)

    class NotSent < StandardError; end
    class Unknown < StandardError; end

    # The bearer, read from its file each time, so a rotated token needs no
    # restart; nil when the file is missing, empty or not one token. Never
    # logged, nor named in an error or a result.
    def self.token(file = DurableAssistants.config(:voice, :call_trigger_token_file))
      token = File.read(file.to_s, 1_024)&.chomp
      token if TOKEN.match?(token.to_s)
    rescue Errno::ENOENT
      nil
    rescue SystemCallError, IOError => error
      Rails.error.report(RuntimeError.new("Voice call trigger token file could not be read (#{error.class.name})"), handled: true)
      nil
    end

    # The gateway's Answer; NotSent or Unknown, naming the error's class,
    # never a body.
    def self.ring(url, token, number, **details)
      uri = URI(url)
      request = Net::HTTP::Post.new(uri, "Authorization" => "Bearer #{token}", "Content-Type" => "application/json")
      request.body = { number: number, **details }.to_json
      response = Net::HTTP.start(uri.host, uri.port, nil, use_ssl: uri.scheme == "https",
        open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT, max_retries: 0) { it.request(request) }
      Answer.new(status: response.code.to_i, transcript: response["Transcript"] != "none")
    rescue *NOT_SENT => problem
      raise NotSent, problem.class.name.demodulize
    rescue *MAYBE => problem
      raise Unknown, problem.class.name.demodulize
    end
  end
end
