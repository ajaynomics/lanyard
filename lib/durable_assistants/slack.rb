require "net/http"
require "uri"

module DurableAssistants
  # Slack's Web API, with the person's user token a connector's sign-in holds
  # (McpServer::Slack). Every method is a POST of a form with the token as a
  # Bearer header, which Slack takes for reads and writes alike. Slack answers
  # 200 with ok: false for a refusal, whose error code is what the model reads.
  module Slack
    API = "https://slack.com/api".freeze
    TIMEOUT = 30 # seconds
    # The longest Retry-After waited out within a call; a longer one fails at once, so no worker sleeps
    # through the minute Slack asks for between an unlisted app's reads of a conversation.
    LONGEST_WAIT = 15 # seconds

    class Error < StandardError; end
    # The token is no good: renew it.
    class Unauthorized < Error; end
    # The request may have reached Slack, which gave no answer to go by: a write may have been done.
    class Unanswered < Error; end
    # Slack did nothing, and asks for a wait of this many seconds first.
    class RateLimited < Error
      attr_reader :seconds

      def initialize(method, seconds)
        @seconds = seconds
        super("Slack refused #{method}: ratelimited, retry after #{seconds}s")
      end
    end

    UNAUTHORIZED = %w[ invalid_auth token_expired token_revoked not_authed account_inactive ].freeze
    # Failed before a byte was written.
    UNSENT = [ Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL, Net::OpenTimeout, SocketError ].freeze

    # One Web API method, its JSON back. A rate limit (429) is waited out once,
    # for as long as Slack's Retry-After asks, up to LONGEST_WAIT.
    def self.request(token, method, params = {})
      response = post(token, method, params)
      if response.is_a?(Net::HTTPTooManyRequests)
        seconds = response["Retry-After"].to_i
        raise RateLimited.new(method, seconds) if seconds > LONGEST_WAIT
        wait(seconds)
        response = post(token, method, params)
        raise RateLimited.new(method, response["Retry-After"].to_i) if response.is_a?(Net::HTTPTooManyRequests)
      end
      raise Unauthorized, "Slack turned the token away" if response.is_a?(Net::HTTPUnauthorized)
      raise Unanswered, "Slack failed on #{method}: #{response.code}" if response.is_a?(Net::HTTPServerError)
      answer = parse(response, method)
      return answer if response.is_a?(Net::HTTPSuccess) && answer["ok"] == true
      error = answer["error"].presence || response.code
      raise Unauthorized, "Slack turned the token away (#{error})" if UNAUTHORIZED.include?(error)
      raise Error, "Slack refused #{method}: #{error}".truncate(500)
    rescue *UNSENT => failure
      raise Error, "Could not reach Slack: #{failure.class.name.demodulize}"
    rescue SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, IOError => failure
      raise Unanswered, "Slack didn't answer #{method}: #{failure.class.name.demodulize}"
    end

    # The one network call: the method's form, the token as a Bearer header. No proxy (nil), which would see the token.
    def self.post(token, method, params)
      uri = URI("#{API}/#{method}")
      request = Net::HTTP::Post.new(uri, "Authorization" => "Bearer #{token}", "Accept" => "application/json")
      request.set_form_data(params.compact.transform_keys(&:to_s).transform_values(&:to_s))
      Net::HTTP.start(uri.host, uri.port, nil, use_ssl: true, max_retries: 0, open_timeout: TIMEOUT, read_timeout: TIMEOUT) { it.request(request) }
    end

    def self.parse(response, method)
      answer = JSON.parse(response.body.to_s)
      answer.is_a?(Hash) ? answer : {}
    rescue JSON::ParserError
      Rails.error.report(JSON::ParserError.new("Slack's answer to #{method} is not valid JSON"), handled: true)
      raise Unanswered, "Slack's answer to #{method} could not be read"
    end

    def self.wait(seconds) = sleep(seconds)
    private_class_method :post, :parse, :wait
  end
end
