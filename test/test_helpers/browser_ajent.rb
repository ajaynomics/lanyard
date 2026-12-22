require "rack"

# The OIDC provider as the browser meets it in the system tests, on this
# machine where the browser can reach it: its own sign-in page, its authorize
# page and its RP-Initiated Logout. It remembers who is signed in by its own
# cookie, as the provider does. A sign-out ends that session only when it names
# this app: the ID token the provider gave the app at sign-in (`id_token`, from
# sign_in_via_ajent), or, without one, the app's client_id. Every sign-out it
# is sent is kept in `sign_outs`, for a test to check what the app sent.
class BrowserAjent
  attr_accessor :id_token, :server
  attr_reader :sign_outs

  def initialize(client_id: Rails.application.config.x.oidc.client_id)
    @client_id = client_id
    forget
  end

  # Between tests: no token given out, no sign-out received.
  def forget
    @id_token = nil
    @sign_outs = []
  end

  def base_url = server.base_url

  def call(env)
    request = Rack::Request.new(env)
    case request.path
    when "/sign_in"
      page("Signed in at the provider.") { Rack::Utils.set_cookie_header!(it, "ajent", value: "1", path: "/") }
    when "/authorize"
      page(request.cookies["ajent"] ? "Already signed in." : "Sign in to the provider")
    when "/logout"
      @sign_outs << request.params
      [ 303, { "location" => request.params["post_logout_redirect_uri"].presence || "/sign_in" }, [] ].tap do |response|
        Rack::Utils.delete_cookie_header!(response[1], "ajent", path: "/") if names_this_app?(request.params)
      end
    else [ 404, {}, [] ]
    end
  end

  private
    def names_this_app?(params)
      if params["id_token_hint"].present?
        @id_token.present? && params["id_token_hint"] == @id_token && params["client_id"].in?([ nil, @client_id ])
      else
        params["client_id"] == @client_id
      end
    end

    def page(text)
      headers = { "content-type" => "text/html" }
      yield headers if block_given?
      [ 200, headers, [ "<!doctype html><title>Provider</title><p>#{text}</p>" ] ]
    end
end
