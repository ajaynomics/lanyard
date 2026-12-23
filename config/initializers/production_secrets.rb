require "mail"

# What production cannot boot without, listed once.
#
# Per-service configuration stays a config_for line in config/application.rb;
# required-secret checking belongs here so a missing value fails the boot
# loudly instead of surfacing as a nil deep inside a request. Every role that
# boots the whole app (web and job) hits this, so each role's env needs the
# same values.
#
# A way in is required: an OIDC client at the sign-in provider. Without one nobody can
# sign in. GlitchTip is optional: without a DSN errors stay in the logs
# (config/initializers/glitchtip.rb). Web Push is optional too, but half of it
# is a mistake: one VAPID key without the other, or keys with no subject, would
# leave notifications silently off (config/web_push.yml). When SMTP is set, the
# install's own sender (app.mailer_from) must name a real domain, not @localhost,
# or mail providers reject invitations and alerts at delivery time.
# The check is a module of its own so test/config_test.rb can run it: the boot
# never does in a test, and CI's production boot skips it.
module ProductionSecrets
  REQUIRED = {
    app: %i[url],
    oidc: %i[issuer client_id client_secret]
  }.freeze

  # Optional services: once a value on the left is set, every one on the right is required.
  REQUIRED_ONCE_STARTED = {
    web_push: [ %i[public_key private_key], %i[public_key private_key subject] ]
  }.freeze

  def self.missing(config = Rails.application.config.x)
    started = REQUIRED_ONCE_STARTED.select { |service, (starts, _)| starts.any? { config.public_send(service)&.[](it).present? } }
    required = REQUIRED.merge(started.transform_values(&:last))
    missing = required.flat_map do |service, keys|
      keys.select { config.public_send(service)&.[](it).blank? }.map { "config.x.#{service}.#{it} (see config/#{service}.yml)" }
    end
    if config.mail&.[](:smtp_address).present? && !deliverable_sender?(config.app&.[](:mailer_from))
      missing << "config.x.app.mailer_from (set APP__MAILER_FROM or MAIL__DOMAIN, not @localhost; see config/app.yml)"
    end
    starter = config.app&.[](:starter_computer).presence
    computers = Array(config.pi_durable&.[](:computers))
    self_serve_boxd = config.pi_durable&.[](:self_serve_boxd) == true
    if self_serve_boxd && !computers.include?("boxd")
      missing << "config.x.pi_durable.computers must include boxd when PI_DURABLE__SELF_SERVE_BOXD is true (see config/pi_durable.yml)"
    end
    if starter.present? && !computers.include?(starter)
      missing << "config.x.app.starter_computer (#{starter}) must be listed in PI_DURABLE__COMPUTERS (see config/app.yml, config/pi_durable.yml)"
    end
    if starter == "boxd" && !self_serve_boxd
      missing << "config.x.pi_durable.self_serve_boxd must be true when APP__STARTER_COMPUTER is boxd (see config/pi_durable.yml, config/app.yml)"
    end
    missing
  end

  def self.deliverable_sender?(value)
    return false if value.blank?

    domain = Mail::Address.new(value.to_s).domain.to_s.downcase
    domain.present? && domain != "localhost" && !domain.end_with?(".localhost")
  rescue Mail::Field::ParseError
    false
  end

  def self.check!(config = Rails.application.config.x)
    missing = missing(config)
    return if missing.empty?

    raise <<~ERROR
      Missing required production configuration:
        #{missing.join("\n  ")}

      Each value resolves from ENV first, then Rails encrypted credentials.
    ERROR
  end
end

Rails.application.config.after_initialize do
  # Asset precompile in the Docker build runs without real secrets, and so does
  # the production boot step in bin/ci.
  next if ENV["SECRET_KEY_BASE_DUMMY"]
  next unless Rails.env.production?

  ProductionSecrets.check!
end
