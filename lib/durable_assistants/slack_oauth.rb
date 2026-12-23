require "net/http"
require "uri"

module DurableAssistants
  # Slack's OAuth v2 for this install's own Slack app (McpServer::SlackSignIn):
  # the page that lets it in as the person (user scopes only), and
  # oauth.v2.access for her user token, then for each renewal. With token
  # rotation on, a refresh token works once and each renewal brings a new one.
  module SlackOauth
    AUTHORIZE = "https://slack.com/oauth/v2/authorize".freeze
    ACCESS = URI("https://slack.com/api/oauth.v2.access")
    TIMEOUT = 10 # seconds, to connect and to read
    # The answers that end the sign-in: only a new one helps.
    REFUSED = %w[ invalid_refresh_token token_revoked token_expired invalid_auth account_inactive ].freeze

    class Error < StandardError; end
    # Slack won't renew the sign-in.
    class GrantRefused < Error; end
    # The request never reached Slack, so a refresh token in it is unspent.
    class Unsent < Error; end

    # Where the person is sent to let the app in, as herself.
    def self.authorize_url(client_id:, user_scope:, redirect_uri:, state:)
      "#{AUTHORIZE}?#{URI.encode_www_form(client_id: client_id, user_scope: user_scope, redirect_uri: redirect_uri, state: state)}"
    end

    # The code from the callback, for her user token, its refresh token, and her team and id.
    def self.exchange(client, code:, redirect_uri:)
      answer = access(code: code, redirect_uri: redirect_uri, **client)
      user = answer["authed_user"].to_h
      raise Error, "Slack gave no user token" if user["access_token"].blank?
      user.slice("access_token", "refresh_token", "token_type", "expires_in")
        .merge("team_id" => answer.dig("team", "id"), "team_name" => answer.dig("team", "name"), "user_id" => user["id"]).compact
    end

    # A fresh user token, and the new refresh token that replaces the one sent.
    # A renewal's come at the top of the answer, unlike the code's.
    def self.refresh(client, refresh_token)
      fresh = access(grant_type: "refresh_token", refresh_token: refresh_token, **client)
      raise Error, "Slack gave no user token" if fresh["access_token"].blank?
      fresh.slice("access_token", "refresh_token", "token_type", "expires_in")
    end

    # Slack's error code, never what was sent: the form carries the secret and a token.
    def self.access(form)
      request = Net::HTTP::Post.new(ACCESS)
      request.set_form_data(form.transform_keys(&:to_s))
      # No proxy (nil), which would see the secret.
      response = Net::HTTP.start(ACCESS.host, ACCESS.port, nil, use_ssl: true, max_retries: 0, open_timeout: TIMEOUT, read_timeout: TIMEOUT) { it.request(request) }
      answer = begin
        JSON.parse(response.body.to_s)
      rescue JSON::ParserError
        Rails.error.report(JSON::ParserError.new("Slack's sign-in answer is not valid JSON"), handled: true)
        {}
      end
      answer = {} unless answer.is_a?(Hash)
      return answer if response.is_a?(Net::HTTPSuccess) && answer["ok"] == true
      raise GrantRefused, "Slack refused the sign-in (#{answer["error"]})" if REFUSED.include?(answer["error"])
      raise Error, "Slack could not sign in (#{[ response.code, answer["error"] ].compact.join(" ")})"
    rescue Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Net::OpenTimeout, SocketError => failure
      raise Unsent, "Could not reach Slack: #{failure.class.name.demodulize}"
    rescue SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, IOError => failure
      raise Error, "Could not reach Slack: #{failure.class.name.demodulize}"
    end
    private_class_method :access
  end
end
