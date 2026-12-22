config = Rails.application.config.x.glitchtip

# GlitchTip is optional everywhere (production_secrets.rb): without a DSN,
# errors stay in the logs and Sentry is never initialised. What a report
# holds is sentry-ruby's default, with nothing of ours in between: no request bodies, locals, query strings, bind values or job
# arguments. A breadcrumb keeps a query's SQL, as sentry-rails records it.
if config.dsn.present?
  Sentry.init do |sentry|
    sentry.dsn = config.dsn
    sentry.environment = ENV.fetch("DEPLOYMENT_ENVIRONMENT", Rails.env.to_s)
    sentry.release = DurableAssistants.revision
    # Falcon runs many requests on one thread; a per-thread scope would put one
    # request's user and breadcrumbs on another request's error.
    sentry.hub_isolation_level = :fiber

    # Rails 8's error reporter is the idiomatic entry point; this subscribes
    # Sentry to it so Rails.error.report reaches GlitchTip, and picks up the
    # exceptions Rails rescues internally rather than only the ones that
    # escape to a 500.
    sentry.rails.register_error_subscriber = true
    sentry.rails.report_rescued_exceptions = true
    # :http_logger is deliberately absent: it patches Net::HTTP and can attach
    # a request body to a breadcrumb.
    sentry.breadcrumbs_logger = [ :active_support_logger ]
    sentry.max_breadcrumbs = 100

    # A slow edge handshake once dropped a real error; sending runs off the
    # request path.
    sentry.transport.open_timeout = 5
    sentry.transport.timeout = 10

    # Traces already go to the shared cell over OTLP; this is errors only.
    sentry.traces_sample_rate = 0.0
  end

  # An operator's bin/rails runner or console is not the app: its typos, its exit 1 and its script's errors go to
  # its own terminal and exit, not GlitchTip. The scripts that call
  # runner read its exit and output; none looks in GlitchTip. Closed, Sentry sends nothing, by sentry-rails'
  # runner hook or the error subscriber alike.
  Rails.application.runner { Sentry.close }
  Rails.application.console { Sentry.close }
end

# sentry-rails declares its Action Cable connection hooks private, and Rails
# 8.2 calls handle_open and handle_close on the connection directly, so every
# /cable connection fails. Calling public is a no-op once sentry-rails makes
# them public (getsentry/sentry-ruby#2975) and raises loudly if they are
# renamed or removed.
ActiveSupport.on_load(:action_cable_connection) do
  Sentry::Rails::ActionCableExtensions::Connection.module_eval do
    public :handle_open, :handle_close
  end
end
