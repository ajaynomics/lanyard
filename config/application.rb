require_relative "boot"

require "rails"
require "active_model/railtie"
require "active_job/railtie"
require "active_record/railtie"
require "active_storage/engine"
require "action_controller/railtie"
require "action_mailer/railtie"
require "action_mailbox/engine"
require "action_view/railtie"
require "action_cable/engine"
require "rails/test_unit/railtie"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

module DurableAssistants
  # The deployed revision, for telemetry and error reports.
  #
  # Kamal sets KAMAL_VERSION on every container it runs. REVISION is only a
  # builder arg unless the Dockerfile promotes it, so reading REVISION alone
  # silently yields nil in production.
  def self.revision
    ENV["KAMAL_VERSION"].presence || ENV["REVISION"].presence
  end

  # Safe reader for config.x. Unset keys on config.x are truthy empty
  # OrderedOptions; this collapses nil / "" / {} / [] / empty OrderedOptions
  # to the default. false and 0 pass through.
  def self.config(*path, default: nil)
    raise ArgumentError, "config path required" if path.empty?

    value = Rails.application.config.x.public_send(path.first)
    path.drop(1).each do |key|
      return default unless value.respond_to?(:dig)
      value = value.dig(key)
    end

    return default if value.nil?
    return default if value.respond_to?(:empty?) && value.empty?
    value
  end

  def self.own_instruction_approval
    value = own_instruction_approval_path.read.strip
    { "1" => true, "0" => false, "" => nil }.fetch(value) do
      raise ArgumentError, "Unexpected own_instruction_approval value: #{value.inspect}"
    end
  rescue Errno::ENOENT
    nil
  end

  def self.own_instruction_approval=(value)
    path = own_instruction_approval_path
    File.atomic_write(path, path.dirname) { |file| file.write({ true => "1", false => "0", nil => "" }.fetch(value)) }
  end

  # A path set in ENV or a config file arrives as a String.
  def self.own_instruction_approval_path
    Pathname(config(:app, :instruction_changes_path, default: Rails.root.join("storage", "own_instruction_approval")))
  end
  private_class_method :own_instruction_approval_path

  # Hostnames that only redirect to APP__URL (config/routes.rb).
  def self.redirect_hosts = config(:app, :redirects).to_s.split(",").map(&:strip).compact_blank

  # The hue of the one colour (APP__ACCENT_HUE), a whole number of degrees.
  # config/initializers/accent_hue.rb asks at boot, so a typo fails there.
  def self.accent_hue
    value = config(:app, :accent_hue, default: 255)
    hue = Integer(value.to_s, 10, exception: false)
    return hue if hue && (0..360).cover?(hue)
    raise ArgumentError, "APP__ACCENT_HUE must be a whole number from 0 to 360, not #{value.to_s.inspect}"
  end

  # Boolean setting reader for config/*.yml: accepts "true", "false" or blank,
  # raising ArgumentError at boot on a typo instead of falling through.
  def self.bool_setting(name, value, default: false)
    text = value.to_s.strip
    return default if text.empty?
    return true if text == "true"
    return false if text == "false"

    raise ArgumentError, "#{name} must be true, false or blank, not #{value.inspect}"
  end

  # Enum setting reader for config/*.yml: accepts any allowed value or blank,
  # raising ArgumentError at boot on a typo instead of falling through.
  def self.enum_setting(name, value, allowed:, default:)
    text = value.to_s.strip
    return default if text.empty?
    return text if allowed.include?(text)

    raise ArgumentError, "#{name} must be #{allowed.join(', ')} or blank, not #{value.inspect}"
  end

  # Every setting's ENV name (SERVICE__KEY), from the reads under config: what
  # an install may set. Rails reads ENV by these names only, so any other is
  # a typo or a retired setting.
  def self.settings_read
    Dir[File.expand_path("**/*.{yml,rb}", __dir__)].flat_map do |path|
      File.read(path).scan(/creds\.(?:option|require)\(\s*:(\w+)\s*,\s*:(\w+)/).map { |service, key| "#{service}__#{key}".upcase }
    end.to_set
  end

  # The SERVICE__KEY names in env the app reads nowhere: a typo or a retired
  # setting. Boot warns of them and goes on, since a refused boot would take an
  # install down on a plain restart; bin/rails settings:check fails on them.
  def self.unknown_settings(env)
    (env.keys.grep(/\A[A-Z][A-Z0-9_]*__[A-Z0-9_]+\z/) - settings_read.to_a).sort
  end

  # The office's connectors: core's, then an install's own beside them from
  # a file it keeps (config/install_connectors.local.yml, docs/office.md),
  # each under the same rules. One can't replace core's of the same name.
  def self.install_connectors(own, local)
    return own unless local.exist?
    extra = Rails.application.config_for(local)
    clash = own.keys.map(&:to_s) & extra.keys.map(&:to_s)
    raise ArgumentError, "#{local.basename} can't redefine #{clash.to_sentence}: it is core's" if clash.any?
    HidesSecrets.hide(own.merge(extra))
  end

  # Printing a setting (inspect, to_s, pp: what `bin/rails runner 'p ...'`
  # shows) names a secret but never shows its value, by the names the logs
  # filter (config/initializers/filter_parameter_logging.rb). Reading one is
  # unchanged. Every hash in a setting, however deep, prints so.
  module HidesSecrets
    def self.hide(value)
      case value
      when Hash then value.each_value { hide(it) }.extend(self)
      when Array then value.each { hide(it) }
      end
      value
    end

    def inspect = shown.inspect
    def to_s = inspect
    def pretty_print(printer) = printer.pp(shown)

    private
      def shown = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters).filter(to_h)
  end

  # Every name the internet reaches this app by.
  def self.public_hosts = [ URI(config(:app, :url).to_s).host, *redirect_hosts ].compact

  # Where the app reaches another container on its host, inside the host: an
  # office service (config/deploy.example.yml) or its own web role. Kamal
  # names an accessory <service>-<accessory>, and each app container
  # <service>-<role>-<destination>-<version>, whose service this recovers; the
  # web role's network-alias is <service>-web by the same rule. So an install
  # sets none of these addresses. Outside Kamal there is none.
  def self.kamal_url(name, rest = "")
    container = ENV.fetch("KAMAL_CONTAINER_NAME", "").delete_suffix("-#{ENV["KAMAL_VERSION"]}").delete_suffix("-#{ENV["KAMAL_DESTINATION"]}")
    service = container[/\A(.+)-[^-]+\z/, 1]
    "http://#{service}-#{name}#{rest}" if service
  end

  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.2

    # No response says how long the server took (X-Runtime).
    config.middleware.delete Rack::Runtime

    # Content is written as plaintext and read either way (EncryptsContent);
    # exact lookups must also find values a sealing release wrote. Each
    # credential refuses plaintext on its own declaration.
    config.active_record.encryption.support_unencrypted_data = true
    config.active_record.encryption.extend_queries = true

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    #
    # Once, not reloadable: config/initializers/ reach into lib/ at boot
    # (DurableAssistants::Telemetry), and only the once-autoloader is
    # ready that early.
    config.autoload_lib_once(ignore: %w[assets tasks])

    # No variants, ever: without this every boot warns that the
    # image_processing gem is missing.
    config.active_storage.variant_processor = :disabled

    # Routing a message the catch-all box held is the second half of its
    # arrival, so it waits where the first half did and not behind the
    # minute's sweeps on the shared threads (config/queue.yml, #262). Texts
    # come this way too, forwarded as mail.
    config.action_mailbox.queues.routing = :mail

    config.x.agent_computers = Rails.root.join("storage/agent/computers")

    # Every service's settings print without their secrets (HidesSecrets).
    def config_for(...) = HidesSecrets.hide(super)

    # Every service's configuration, read once here rather than in one-line
    # initializers (those load too late and in alphabetical order). Values are
    # read in the YAML with Rails.app.creds.option: ENV under SERVICE__KEY,
    # then encrypted credentials. config/environments/*.rb loads after this,
    # so an environment may override any of it.
    DurableAssistants.unknown_settings(ENV.to_h).each { warn "#{it} is no setting this app reads (.env.example); bin/rails settings:check" }
    config.x.app = config_for(:app)
    config.x.database_store = config_for(:database_store)
    config.x.glitchtip = config_for(:glitchtip)
    config.x.oidc = config_for(:oidc)
    config.x.analytics = config_for(:analytics)
    config.x.pi_durable = config_for(:pi_durable)
    config.x.gateway = config_for(:gateway)
    config.x.access = config_for(:access)
    config.x.alerts = config_for(:alerts)
    config.x.connectors = config_for(:connectors)
    config.x.concourse = config_for(:concourse)
    config.x.passbolt = config_for(:passbolt)
    config.x.forge = config_for(:forge)
    config.x.mail = config_for(:mail)
    config.x.campfire = config_for(:campfire)
    config.x.voipms = config_for(:voipms)
    config.x.telnyx = config_for(:telnyx)
    config.x.voice = config_for(:voice)
    config.x.link = config_for(:link)
    config.x.bluebubbles = config_for(:bluebubbles)
    config.x.caldav = config_for(:caldav)
    config.x.mxroute = config_for(:mxroute)
    config.x.web_push = config_for(:web_push)
    config.x.apns = config_for(:apns)
    # The office's connectors, each on once its key is set (docs/office.md).
    config.x.install_connectors = config_for(:install_connectors)
      .then { DurableAssistants.install_connectors(it, Rails.root.join("config/install_connectors.local.yml")) }
    # Whose workspaces use those connectors' shared keys.
    config.x.office = config_for(:office)

    # Falcon serves each request on a fiber, so per-request state and database
    # connections are per fiber. Solid Queue's workers run threads
    # (config/queue.yml), and each thread has its own fiber, so fiber isolation
    # holds for jobs too.
    config.active_support.isolation_level = :fiber

    # A page draws its live changes in the order they were broadcast: a call
    # added before its sibling stays above it. Action Cable hands each
    # broadcast to a pool of ten threads (Solid Cable's listener too), and two
    # sent together can then reach the page in either order (#61). One thread
    # delivers them in turn; each is only a write to a socket. At our scale
    # order matters more than concurrency. Nine runs streaming at once showed
    # no clear rise in delivery time (#127); revisit this if broadcast latency
    # shows up.
    config.action_cable.executor_pool_size = 1

    # An install is one person's own, never a search result: no page, picture
    # or file is to be indexed, whatever links to it (the layouts' meta says so
    # too; robots.txt lets crawlers fetch pages to read this). Only its public
    # site may be, where APP__INDEXABLE_SITE turns that on (MarketingPagesController, PricingPagesController).
    config.action_dispatch.default_headers["X-Robots-Tag"] = "noindex, nofollow"
  end
end
