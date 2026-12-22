module DurableAssistants
  # OIDC sign-in for people, through the sign-in provider.
  #
  # Discovery is on, so endpoint paths are never hardcoded. PKCE is mandatory
  # on the provider's side (force_pkce), so it is not optional here either.
  #
  # `email` carries email and email_verified; `profile` carries the name.
  module Oidc
    # Not being able to reach the provider, or a server error from it, as
    # opposed to its refusal. Sign-in then fails closed with its own page.
    UNREACHABLE = [ Faraday::Error, SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError,
                    OpenIDConnect::Discovery::DiscoveryFailed ].freeze

    module_function

    # Without a client an install has no sign-in request at all (config/initializers/omniauth.rb).
    def configured?(config = Rails.application.config.x.oidc)
      config.issuer.present? && config.client_id.present? && config.client_secret.present?
    end

    # What the sign-in page calls the provider.
    def label(config = Rails.application.config.x.oidc) = config.name.presence || "SSO"

    # The provider (Devise) sends the confirmation email again from here.
    def confirmation_url(config = Rails.application.config.x.oidc) = "#{config.issuer}/users/confirmation/new"

    def unreachable?(error)
      UNREACHABLE.any? { error.is_a?(it) } || (error.respond_to?(:status) && error.status.to_i >= 500)
    end

    # The provider's end_session_endpoint, from its discovery document (OIDC RP-Initiated Logout), coming back
    # to `returning_to`. The ID token a session signed in with says who is signing out; without one, this app's
    # client is named instead. Nil without a provider, or when the provider cannot be reached: then only the
    # session here ends.
    def sign_out_url(returning_to:, id_token: nil, config: Rails.application.config.x.oidc)
      return unless configured?(config)
      endpoint = OpenIDConnect::Discovery::Provider::Config.discover!(config.issuer).end_session_endpoint
      return if endpoint.blank?
      asking = id_token ? { id_token_hint: id_token } : { client_id: config.client_id }
      URI(endpoint).tap do |url|
        url.query = [ url.query.presence, asking.merge(post_logout_redirect_uri: returning_to).to_query ].compact.join("&")
      end.to_s
    rescue *UNREACHABLE, URI::InvalidURIError => error
      Rails.error.report(RuntimeError.new("OIDC sign-out discovery failed (#{error.class.name})"), handled: true)
      nil
    end

    # The prompts a sign-in POST may ask the provider for: "create" opens its sign-up
    # (Hire yours on the sign-in page). Any other is dropped.
    PROMPTS = %w[ create ].freeze

    # OmniAuth's setup hook, on the strategy's own copy for this request, so
    # the prompt reaches the authorize redirect for this sign-in only.
    def ask_for_prompt(env)
      prompt = Rack::Request.new(env).params["prompt"]
      env["omniauth.strategy"].options.prompt = prompt if PROMPTS.include?(prompt)
    end

    def provider_options(config = Rails.application.config.x.oidc)
      {
        name: :ajent,
        setup: ->(env) { ask_for_prompt(env) },
        issuer: config.issuer,
        discovery: true,
        scope: %i[openid email profile],
        response_type: :code,
        uid_field: "sub",
        pkce: true,
        # Left unset, the gem trusts the alg header on the token it is about
        # to verify, and an HS256 header routes verification to the client
        # secret instead of the JWKS. Pinning RS256 keeps the algorithm ours.
        client_signing_alg: :RS256,
        extra_authorize_params: { connection: config.connection.presence }.compact,
        client_options: {
          identifier: config.client_id,
          secret: config.client_secret,
          redirect_uri: config.callback_uri
        }
      }
    end
  end
end
