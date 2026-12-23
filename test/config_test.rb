require "test_helper"
require "open3"

class ConfigTest < ActiveSupport::TestCase
  test "config collapses empty values to the default and passes false and zero through" do
    config = Rails.application.config.x

    config.scratch = ActiveSupport::OrderedOptions.new
    config.scratch.flag = false
    config.scratch.count = 0
    config.scratch.blank = ""
    config.scratch.nested = { "key" => "value" }

    assert_equal false, DurableAssistants.config(:scratch, :flag, default: true)
    assert_equal 0, DurableAssistants.config(:scratch, :count, default: 5)
    assert_equal "fallback", DurableAssistants.config(:scratch, :blank, default: "fallback")
    assert_equal "fallback", DurableAssistants.config(:scratch, :missing, default: "fallback")
    assert_equal "value", DurableAssistants.config(:scratch, :nested, "key")
    assert_equal "fallback", DurableAssistants.config(:never_configured, :key, default: "fallback")
    assert_raises(ArgumentError) { DurableAssistants.config }
  ensure
    # Nothing can remove a key from config.x; nil reads as unset to the reader.
    config.scratch = nil
  end

  test "the install's own-instruction approval reads and writes a path set as a string" do
    Dir.mktmpdir("instruction-changes") do |directory|
      path = File.join(directory, "setting")
      with_setting(:app, :instruction_changes_path, path) do
        assert_nil DurableAssistants.own_instruction_approval

        DurableAssistants.own_instruction_approval = false
        assert_equal false, DurableAssistants.own_instruction_approval

        DurableAssistants.own_instruction_approval = nil
        assert_nil DurableAssistants.own_instruction_approval

        File.write(path, "1\n")
        assert_equal true, DurableAssistants.own_instruction_approval

        File.write(path, " 0 \n")
        assert_equal false, DurableAssistants.own_instruction_approval

        %w[ yes 2 ].each do |bad|
          File.write(path, bad)
          assert_raises(ArgumentError) { DurableAssistants.own_instruction_approval }
        end
      end
    end
  end

  test "revision prefers KAMAL_VERSION, and an empty one is no revision" do
    with_env("KAMAL_VERSION" => "abc123", "REVISION" => "stale") { assert_equal "abc123", DurableAssistants.revision }
    with_env("KAMAL_VERSION" => "", "REVISION" => "") { assert_nil DurableAssistants.revision }
  end

  test "the accent hue is a whole number of degrees, or the boot fails" do
    config = Rails.application.config.x.app
    original = config[:accent_hue]
    { 0 => 0, "360" => 360, nil => 255, "" => 255 }.each do |value, hue|
      config[:accent_hue] = value
      assert_equal hue, DurableAssistants.accent_hue
    end
    [ "361", "-1", "emerald", "160.5" ].each do |value|
      config[:accent_hue] = value
      error = assert_raises(ArgumentError) { DurableAssistants.accent_hue }
      assert_match "APP__ACCENT_HUE", error.message
    end
  ensure
    config[:accent_hue] = original
  end

  test "Claude route configuration keeps the exact labels in order, not their sockets" do
    with_env("PI_DURABLE__CLAUDE_ROUTES" => "owner@example.test=/a.sock, spare=/b.sock") do
      Rails.app.creds.reload
      with_setting(:pi_durable, :claude_routes, Rails.application.config_for(:pi_durable).fetch(:claude_routes)) do
        assert_equal [ "owner@example.test", "spare" ], Agent.claude_routes
      end
    end
  ensure
    Rails.app.creds.reload
  end

  test "every service config is loaded where the initializers can read it" do
    %i[app glitchtip oidc analytics].each do |service|
      assert Rails.application.config.x.public_send(service).present?, "config.x.#{service} is empty; see config/#{service}.yml"
    end
  end

  test "voice defaults to off with no secret or key, on gpt-live-1.1" do
    assert_equal [ false, nil, nil, "gpt-live-1.1" ], DurableAssistants.config(:voice).values_at(:enabled, :webhook_secret, :api_key, :model)
  end

  test "the call trigger's bearer is only ever a file's path, never the token itself" do
    voice = DurableAssistants.config(:voice)
    assert voice.key?(:call_trigger_token_file)
    assert_nil voice[:call_trigger_token_file]
    assert_not voice.key?(:call_trigger_token)
  end

  test "the voice agent may call any number, so no one number is a setting" do
    assert_not DurableAssistants.config(:voice).key?(:call_number)
    assert_not DurableAssistants.respond_to?(:voice_call_number)
  end

  test "the secrets check reads the app's real configuration, not only a stand-in for it" do
    assert_kind_of Array, ProductionSecrets.missing
  end

  test "production cannot boot without the app url and a complete sign-in client" do
    complete = { app: { url: "https://assistants.example" }, oidc: { issuer: "https://id.example", client_id: "id", client_secret: "secret" } }
    assert_empty ProductionSecrets.missing(config_like(complete))

    blank = config_like(complete.deep_merge(app: { url: "" }, oidc: { client_secret: nil }))
    assert_equal [ "config.x.app.url (see config/app.yml)", "config.x.oidc.client_secret (see config/oidc.yml)" ], ProductionSecrets.missing(blank)
    assert_equal 4, ProductionSecrets.missing(config_like({})).size, "a service with no config at all is missing every key"

    error = assert_raises(RuntimeError) { ProductionSecrets.check!(blank) }
    assert_match "config.x.oidc.client_secret", error.message
  end

  test "Web Push is optional, but once a key is set the pair and a subject are required" do
    complete = { app: { url: "https://assistants.example" }, oidc: { issuer: "https://id.example", client_id: "id", client_secret: "secret" } }
    assert_empty ProductionSecrets.missing(config_like(complete.merge(web_push: { subject: "mailto:ops@example.com" })))
    assert_empty ProductionSecrets.missing(config_like(complete.merge(web_push: { public_key: "pub", private_key: "priv", subject: "mailto:ops@example.com" })))
    assert_equal [ "config.x.web_push.private_key (see config/web_push.yml)", "config.x.web_push.subject (see config/web_push.yml)" ],
      ProductionSecrets.missing(config_like(complete.merge(web_push: { public_key: "pub" })))
  end

  test "production cannot boot with SMTP configured and a localhost or invalid mailer_from" do
    complete = { app: { url: "https://assistants.example" }, oidc: { issuer: "https://id.example", client_id: "id", client_secret: "secret" } }
    smtp = { mail: { smtp_address: "smtp.example.com" } }

    assert_empty ProductionSecrets.missing(config_like(complete.deep_merge(app: { mailer_from: "durable_assistants@localhost" })))
    assert_empty ProductionSecrets.missing(config_like(complete.deep_merge(smtp).deep_merge(app: { mailer_from: "no-reply@example.com" })))
    assert_empty ProductionSecrets.missing(config_like(complete.deep_merge(smtp).deep_merge(app: { mailer_from: "Acorn <no-reply@example.com>" })))

    [ nil, "", "durable_assistants@localhost", "Acorn <no-reply@localhost>", "no-reply@sub.localhost", "not-an-address" ].each do |bad|
      missing = ProductionSecrets.missing(config_like(complete.deep_merge(smtp).deep_merge(app: { mailer_from: bad })))
      assert_equal [ "config.x.app.mailer_from (set APP__MAILER_FROM or MAIL__DOMAIN, not @localhost; see config/app.yml)" ],
        missing, "expected #{bad.inspect} to fail"
    end
  end

  test "production cannot boot with PI_DURABLE__COMPUTERS, PI_DURABLE__SELF_SERVE_BOXD, and APP__STARTER_COMPUTER out of sync" do
    base = { app: { url: "https://assistants.example" }, oidc: { issuer: "https://id.example", client_id: "id", client_secret: "secret" } }

    [
      { pi_durable: { computers: %w[ sprites ], self_serve_boxd: false }, app: { starter_computer: "sprites" } },
      { pi_durable: { computers: %w[ sprites boxd ], self_serve_boxd: false }, app: { starter_computer: "sprites" } },
      { pi_durable: { computers: %w[ sprites boxd ], self_serve_boxd: true }, app: { starter_computer: "sprites" } },
      { pi_durable: { computers: %w[ sprites boxd ], self_serve_boxd: true }, app: { starter_computer: "boxd" } },
      { pi_durable: { computers: %w[ boxd ], self_serve_boxd: true }, app: { starter_computer: "boxd" } }
    ].each do |valid|
      assert_empty ProductionSecrets.missing(config_like(base.deep_merge(valid))), "expected valid: #{valid.inspect}"
    end

    no_opt_in = config_like(base.deep_merge(pi_durable: { computers: %w[ sprites boxd ], self_serve_boxd: false }, app: { starter_computer: "boxd" }))
    assert_equal [ "config.x.pi_durable.self_serve_boxd must be true when APP__STARTER_COMPUTER is boxd (see config/pi_durable.yml, config/app.yml)" ],
      ProductionSecrets.missing(no_opt_in)

    missing_boxd = config_like(base.deep_merge(pi_durable: { computers: %w[ sprites ], self_serve_boxd: true }, app: { starter_computer: "sprites" }))
    assert_equal [ "config.x.pi_durable.computers must include boxd when PI_DURABLE__SELF_SERVE_BOXD is true (see config/pi_durable.yml)" ],
      ProductionSecrets.missing(missing_boxd)

    missing_starter = config_like(base.deep_merge(pi_durable: { computers: %w[ boxd ], self_serve_boxd: true }, app: { starter_computer: "sprites" }))
    assert_equal [ "config.x.app.starter_computer (sprites) must be listed in PI_DURABLE__COMPUTERS (see config/app.yml, config/pi_durable.yml)" ],
      ProductionSecrets.missing(missing_starter)

    error = assert_raises(RuntimeError) { ProductionSecrets.check!(no_opt_in) }
    assert_match "self_serve_boxd", error.message
  end

  test "legal_dir is APP__LEGAL_DIR's folder, and unset or blank there is none" do
    legal_dir = ->(raw) do
      with_env("APP__LEGAL_DIR" => raw) do
        Rails.app.creds.reload
        Rails.application.config_for(:app, env: "production")[:legal_dir]
      end
    end

    assert_equal "/rails/legal", legal_dir.("/rails/legal")
    assert_nil legal_dir.(nil)
    assert_nil legal_dir.("")
  ensure
    Rails.app.creds.reload
  end

  test "mailer_from uses APP__MAILER_FROM, then no-reply@MAIL__DOMAIN, then localhost" do
    mailer_from = ->(env) do
      with_env(env) do
        Rails.app.creds.reload
        Rails.application.config_for(:app)[:mailer_from]
      end
    end

    assert_equal "Acorn <no-reply@example.com>", mailer_from.({ "APP__MAILER_FROM" => "Acorn <no-reply@example.com>", "MAIL__DOMAIN" => "other.example" })
    assert_equal "no-reply@example.com", mailer_from.({ "APP__MAILER_FROM" => nil, "MAIL__DOMAIN" => "example.com" })
    assert_equal "no-reply@example.com", mailer_from.({ "APP__MAILER_FROM" => "", "MAIL__DOMAIN" => "example.com" })
    assert_equal "durable_assistants@localhost", mailer_from.({ "APP__MAILER_FROM" => "", "MAIL__DOMAIN" => "" })
  ensure
    Rails.app.creds.reload
  end

  test "Web Push's subject is the one set, or the install's mail address" do
    subject = ->(env) do
      with_env(env) do
        Rails.app.creds.reload
        YAML.load(ERB.new(Rails.root.join("config/web_push.yml").read).result, aliases: false).dig("shared", "subject")
      end
    end
    assert_equal "https://ops.example.com", subject.({ "WEB_PUSH__SUBJECT" => "https://ops.example.com", "APP__MAILER_FROM" => "agents@example.com" })
    assert_equal "mailto:agents@example.com", subject.({ "WEB_PUSH__SUBJECT" => "", "APP__MAILER_FROM" => "agents@example.com" })
    assert_equal "mailto:agents@example.com", subject.({ "WEB_PUSH__SUBJECT" => "", "APP__MAILER_FROM" => "Agents <agents@example.com>" }), "the address alone"
    assert_nil subject.({ "WEB_PUSH__SUBJECT" => "", "APP__MAILER_FROM" => "" })
  ensure
    Rails.app.creds.reload
  end

  # Unquoted, a client id of 0123 would read as a number and one starting with
  # ! or & as YAML syntax.
  test "the sign-in client's values stay the strings they were set to" do
    with_env("OIDC__ISSUER" => "&issuer", "OIDC__CLIENT_ID" => "0123", "OIDC__CLIENT_SECRET" => "true") do
      Rails.app.creds.reload # it reads ENV once and keeps it
      shared = YAML.load(ERB.new(Rails.root.join("config/oidc.yml").read).result, aliases: false).fetch("shared")

      assert_equal [ "&issuer", "0123", "true" ], shared.values_at("issuer", "client_id", "client_secret")
    end
  ensure
    Rails.app.creds.reload
  end

  test "the sign-in page calls an unnamed provider SSO" do
    with_env("OIDC__NAME" => nil) do
      Rails.app.creds.reload
      shared = YAML.load(ERB.new(Rails.root.join("config/oidc.yml").read).result, aliases: false).fetch("shared")

      assert_equal "SSO", shared["name"]
    end
    [ nil, "" ].each { assert_equal "SSO", DurableAssistants::Oidc.label(ActiveSupport::OrderedOptions.new.merge(name: it)) }
  ensure
    Rails.app.creds.reload
  end

  test "access config downcases configured admins so downstream lower(email) and admin lookups match" do
    with_env("ACCESS__ADMINS" => " Admin@Example.Test , SECOND@example.test , ") do
      Rails.app.creds.reload
      shared = YAML.load(ERB.new(Rails.root.join("config/access.yml").read).result, aliases: false).fetch("shared")

      assert_equal %w[ admin@example.test second@example.test ], shared["admins"]
    end
  ensure
    Rails.app.creds.reload
  end

  test "errors are inert without a DSN, so development and CI never report anywhere" do
    assert_nil Rails.application.config.x.glitchtip.dsn
    assert_not Sentry.initialized?
  end

  test "OIDC discovers its endpoints, pins PKCE and the signing algorithm" do
    options = DurableAssistants::Oidc.provider_options

    assert_equal :ajent, options[:name]
    assert options[:discovery]
    assert options[:pkce]
    assert_equal :RS256, options[:client_signing_alg]
    assert_equal "test_client_id", options.dig(:client_options, :identifier)
  end

  test "OIDC asks the provider for one door only when an install names it" do
    assert_equal({}, DurableAssistants::Oidc.provider_options[:extra_authorize_params])

    with_setting(:oidc, :connection, "google") do
      assert_equal({ connection: "google" }, DurableAssistants::Oidc.provider_options[:extra_authorize_params])
    end
  end

  # No scrubbing of our own (18 Dec: "remove error reporting scrubbing"):
  # an error report is what sentry-ruby sends by default, which keeps request
  # bodies, locals, query strings, bind values and job arguments out.
  test "error reports go out as Sentry's defaults make them, with nothing of ours in between" do
    with_glitchtip_initializer do
      sentry = Sentry.configuration
      assert_nil sentry.before_send
      assert_nil sentry.before_breadcrumb
      assert_not sentry.send_default_pii
      assert_not sentry.include_local_variables
      collected = sentry.data_collection
      assert_equal [], collected.http_bodies
      assert_not collected.queues
      assert_not collected.database_query_data
      assert_equal :off, collected.url_query_params.mode
    end
  end

  test "the time new sign-ups are asked about new recipients from is a full time or blank, and anything else fails the boot" do
    { nil => nil, "" => nil, "2026-12-23T20:00:00Z" => "2026-12-23T20:00:00Z" }.each do |raw, expected|
      with_env("APP__NEW_RECIPIENTS_ASK_SINCE" => raw) do
        Rails.app.creds.reload
        assert_equal [ expected ], [ Rails.application.config_for(:app, env: "production")[:new_recipients_ask_since] ]
      end
    end
    %w[ true tomorrow 2026-12-23 2026-12-23T20:00:00 ].each do |bad|
      with_env("APP__NEW_RECIPIENTS_ASK_SINCE" => bad) do
        Rails.app.creds.reload
        error = assert_raises(ArgumentError) { Rails.application.config_for(:app, env: "production") }
        assert_match "APP__NEW_RECIPIENTS_ASK_SINCE", error.message
      end
    end
  end

  test "boolean and enum switches accept blank, valid values, and reject typos at boot" do
    { nil => "ask", "" => "ask", "ask" => "ask", "allow" => "allow", "everything" => "everything" }.each do |raw, expected|
      with_env("APP__APPROVALS" => raw) do
        Rails.app.creds.reload
        assert_equal expected, Rails.application.config_for(:app, env: "production")[:approvals]
      end
    end
    %w[ allw true ].each do |bad|
      with_env("APP__APPROVALS" => bad) do
        Rails.app.creds.reload
        error = assert_raises(ArgumentError) { Rails.application.config_for(:app, env: "production") }
        assert_match "APP__APPROVALS", error.message
      end
    end

    switches = {
      [ :app, :commands_hint, "APP__COMMANDS_HINT" ] => true,
      [ :app, :campfire, "APP__CAMPFIRE" ] => false,
      [ :app, :concourse, "APP__CONCOURSE" ] => false,
      [ :app, :google_unverified, "APP__GOOGLE_UNVERIFIED" ] => false,
      [ :app, :marketing_pages, "APP__MARKETING_PAGES" ] => false,
      [ :app, :indexable_site, "APP__INDEXABLE_SITE" ] => false,
      [ :app, :sign_up_card, "APP__SIGN_UP_CARD" ] => false,
      [ :app, :paperwork_look, "APP__PAPERWORK_LOOK" ] => false,
      [ :pi_durable, :self_serve_boxd, "PI_DURABLE__SELF_SERVE_BOXD" ] => false,
      [ :link, :test_mode, "LINK__TEST_MODE" ] => false,
      [ :voipms, :order, "VOIPMS__ORDER" ] => false,
      [ :telnyx, :texts_off, "TELNYX__TEXTS_OFF" ] => false
    }
    switches.each do |(file, key, env_name), default|
      { nil => default, "" => default, "true" => true, "false" => false }.each do |raw, expected|
        with_env(env_name => raw) do
          Rails.app.creds.reload
          assert_equal expected, Rails.application.config_for(file, env: "production")[key], "#{env_name}=#{raw.inspect}"
        end
      end
      %w[ 1 yes ].each do |bad|
        with_env(env_name => bad) do
          Rails.app.creds.reload
          error = assert_raises(ArgumentError, "expected #{env_name}=#{bad.inspect} to fail") do
            Rails.application.config_for(file, env: "production")
          end
          assert_match env_name, error.message
        end
      end
    end
  ensure
    Rails.app.creds.reload
  end

  test "dead switches APP__CRM and RYBBIT__REPLAY_MASKING are removed from config" do
    assert_not Rails.application.config_for(:app, env: "production").key?(:crm)
    assert_not Rails.application.config_for(:analytics, env: "production").key?(:replay_masking)
  end

  # A SECTION__KEY name the app reads nowhere, a typo or a retired setting, is
  # found by name, with no list of retired names. Boot only warns, so a restart
  # outside a deploy still comes up; bin/rails settings:check fails on them.
  test "unknown_settings names every SECTION__KEY the app reads nowhere, and nothing else" do
    read = DurableAssistants.settings_read
    assert_operator read.size, :>=, 100
    assert_includes read, "APP__APPROVALS"
    assert_includes read, "ACTIVE_RECORD_ENCRYPTION__PRIMARY_KEY"

    unknown = %w[ APP__APPROVE_EVERYTHING APP__APROVALS APP__WEB_PUSH_ICON OIDC__CLIENTID ]
    env = read.index_with("x").merge(unknown.index_with("x"), "JOB_CONCURRENCY" => "1", "__MISE_DIFF" => "x", "lower__case" => "x")
    assert_equal unknown, DurableAssistants.unknown_settings(env)
    assert_empty DurableAssistants.unknown_settings(read.index_with("x"))
  end

  test "the app boots with an unknown setting and warns by name; settings:check fails on it" do
    known = ENV.to_h.except(*DurableAssistants.unknown_settings(ENV.to_h))

    out, error, status = Open3.capture3(known.merge("APP__APPROVE_EVERYTHING" => "true"), RbConfig.ruby, "bin/rails", "settings:check", chdir: Rails.root)
    assert_equal 1, status.exitstatus, out + error
    assert_match "APP__APPROVE_EVERYTHING", out, "settings:check names it"
    assert_match "APP__APPROVE_EVERYTHING", error, "boot warns, and goes on"

    out, error, status = Open3.capture3(known, RbConfig.ruby, "bin/rails", "settings:check", chdir: Rails.root)
    assert_equal 0, status.exitstatus, out + error
    assert_no_match "APP__", error
  end

  test "settings are read only under config, where boot looks for them" do
    outside = Dir[Rails.root.join("{app,lib}/**/*.{rb,erb,yml}")].select { File.read(it).match?(/creds\.(?:option|require)\(/) }

    assert_empty outside, "read outside config, so settings:check would call them unknown"
  end

  private
    def config_like(services)
      ActiveSupport::OrderedOptions.new.tap do |config|
        services.each { |service, values| config[service] = ActiveSupport::OrderedOptions.new.merge!(values) }
      end
    end

    # The real config/initializers/glitchtip.rb, against an invented DSN; nothing is reported.
    def with_glitchtip_initializer
      with_setting(:glitchtip, :dsn, "https://public@glitchtip.example.com/1") do
        load Rails.root.join("config/initializers/glitchtip.rb")
        yield
      end
    ensure
      Sentry.close
    end

    def with_env(variables)
      previous = ENV.slice(*variables.keys)
      variables.each { |key, value| ENV[key] = value }
      yield
    ensure
      variables.each_key { |key| previous.key?(key) ? ENV[key] = previous[key] : ENV.delete(key) }
      Rails.app.creds.reload # it keeps what ENV held, so a bad value would fail whichever test reads config next
    end
end
