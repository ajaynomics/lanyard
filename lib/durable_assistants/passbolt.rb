require "open3"
require "json"
require "tmpdir"
require "uri"
require_relative "passbolt/native"

module DurableAssistants
  # Read as the agent's own user when it has one, otherwise as the workspace's,
  # otherwise as the install's, on its workspace's own server if it has one,
  # otherwise on the install's (connection_for). HTTPS reads stay in this
  # process. The legacy internal HTTP accessory and saves still use the
  # existing commands. A failed HTTPS read never triggers a second request
  # through the CLI.
  module Passbolt
    # Something went wrong, in words a person or a model can read. Never
    # carries a password or what the command printed.
    class Error < StandardError
      attr_reader :report_context

      def initialize(message = nil, report_context: nil)
        @report_context = report_context&.freeze
        super(message)
      end
    end

    # Never carry $! as cause on a reported error: raw exceptions can hold
    # vault URIs, file paths, or secrets.
    def self.report_safely(klass, message, context: {})
      raise klass, message, cause: nil
    rescue klass => safe
      Rails.error.report(safe, handled: true, context:)
    end

    # A workspace has a server of its own but no user to read it as. Nothing
    # is read anywhere: the install's server is never used in its place.
    class MissingVaultUser < Error; end

    # `answers` are its security questions' answers, each {question, answer}.
    # `account` is a site's separate account box (an account or customer
    # number), saved as a line "Account: ..." in the entry's description.
    SignIn = Data.define(:id, :name, :address, :addresses, :username, :password, :answers, :account) do
      def initialize(addresses: nil, answers: [], account: nil, **) = super
      # The site's host, which the browser's page must be on to be filled. A
      # bare "example.com", as people often save it, means its https site.
      def host
        site = address.to_s.strip
        site = "https://#{site}" unless site.match?(%r{\A[a-z][a-z0-9+.-]*://}i)
        URI.parse(site).host&.downcase&.delete_suffix(".").presence
      rescue URI::InvalidURIError
        Passbolt.report_safely(URI::InvalidURIError, "Saved sign-in has invalid URI")
        nil
      end

      # Printed in an error or a console, never with its password.
      def inspect = "#<SignIn #{name} #{address}>"
      alias_method :to_s, :inspect
    end

    TIMEOUT = 30 # seconds; the command's own --timeout, and passbolt-save's

    # Only these define --json (go-passbolt-cli's internal/cmd/list.go and
    # get.go); any other, such as share, refuses it as an unknown flag and
    # prints nothing worth reading when it succeeds.
    ANSWERS_IN_JSON = %w[ list get ]

    # Flags that would put a secret in the command's arguments: create's
    # --password (-p) and --secret-field, and the key, passphrase and TOTP
    # flags every command takes. A secret goes on standard input instead.
    SECRET_FLAG = /\A(-p|--(password|secret-field|userPassword|userPrivateKey|totpToken|mfaTotpToken)(\z|=))/

    def self.setting(key) = DurableAssistants.config(:passbolt, key)

    def self.configured?(agent)
      connection_for(agent).all?(&:present?)
    rescue MissingVaultUser
      false
    end

    # The accessory's address inside the host. The public one is for people,
    # behind the install's own sign-in (Cloudflare Access, say), which the app
    # could not pass.
    def self.url = setting(:url).presence || DurableAssistants.kamal_url("passbolt")

    # What is shared with the agents: names and addresses, no passwords.
    def self.sign_ins(agent, report: true) = read(agent, "list", report:).map { |entry| listed_sign_in(entry) }.sort_by { it.name.downcase }

    def self.listed_sign_in(entry)
      SignIn.new(id: entry["id"], name: entry["name"].to_s, address: entry["uri"].to_s, addresses: entry["uris"], username: nil, password: nil)
    end
    private_class_method :listed_sign_in

    def self.find_by_name(agent, name)
      sign_ins(agent).find { it.name.casecmp?(name.to_s) } or raise Error, "Nothing called #{name} is shared with the agents."
    end

    # One entry with its password, its answers and its account, for the
    # browser and nothing else.
    def self.sign_in(agent, id, report: true) = secret_entry(read(agent, "read", id: id.to_s, report:), id: id.to_s)

    SCREEN_METADATA_UNAVAILABLE = "Saved passwords need a password manager that can check an exact item's site without reading its secret. This password manager connection cannot do that.".freeze

    def self.screen_sign_in_choice(agent, name, include_vault_user: false)
      connection = reachable_connection_for(agent)
      require_screen_metadata(connection.first)
      options = include_vault_user ? { include_vault_user: true } : {}
      matches = read(agent, "list", connection:, **options).select { |entry| entry["name"].to_s.casecmp?(name) }
      raise Error, "Nothing called #{name} is shared with the agents." if matches.empty?
      raise Error, "More than one item is called #{name}. Use a unique saved sign-in name." unless matches.one?
      entry = matches.first
      [ listed_sign_in(entry), connection.first, screen_route_scope(connection), same_screen_connection(connection), vault_user_id(entry["vault_user_id"]) ]
    end

    def self.screen_sign_in_route(agent) = screen_route_scope(connection_for(agent))

    def self.screen_sign_in_grant_scope(route, vault_user)
      Digest::SHA256.hexdigest([ route, vault_user ].to_json) if route.present? && vault_user_id(vault_user)
    end

    def self.screen_sign_in_metadata(agent, id)
      connection = reachable_connection_for(agent)
      metadata, vault_user = screen_metadata(agent, id, connection)
      return unless metadata
      yield metadata, connection.first, screen_route_scope(connection), same_screen_connection(connection), vault_user
    end

    def self.screen_sign_in(agent, id, expected_vault_user: nil)
      connection = reachable_connection_for(agent)
      metadata, vault_user = screen_metadata(agent, id, connection)
      return if expected_vault_user && expected_vault_user != vault_user
      return unless metadata && yield(metadata, connection.first, screen_route_scope(connection), same_screen_connection(connection), vault_user)
      return unless reachable_connection_for(agent.reload) == connection

      # The secret read logs in separately. It must prove the same account
      # before requesting a secret, even when local settings did not change.
      options = vault_user ? { expected_vault_user: expected_vault_user || vault_user } : {}
      entry = read(agent, "screen-read", id:, connection:, **options)
      return unless entry.slice("id", "name", "uris") == metadata
      return unless connection_for(agent.reload) == connection
      secret_entry(entry, id:)
    end

    def self.screen_metadata(agent, id, connection)
      require_screen_metadata(connection.first)
      entry = read(agent, "metadata", id:, connection:, include_vault_user: true)
      [ entry.slice("id", "name", "uris"), vault_user_id(entry["vault_user_id"]) ] if entry["id"] == id
    end
    private_class_method :screen_metadata

    def self.vault_user_id(value)
      value if value.is_a?(String) && value.match?(/\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z/)
    end
    private_class_method :vault_user_id

    def self.same_screen_connection(connection)
      ->(holder) { connection_for(holder) == connection }
    end
    private_class_method :same_screen_connection

    # Keep route provenance separate from the verified account and from the
    # transient connection comparison. None of the secrets enter either digest.
    def self.screen_route_scope(connection)
      origin, _, _, user_source, server_source = connection
      Digest::SHA256.hexdigest([ origin, user_source, server_source ].to_json)
    end
    private_class_method :screen_route_scope

    def self.secret_entry(entry, id:)
      SignIn.new(id:, name: entry["name"].to_s, address: entry["uri"].to_s, addresses: entry["uris"], username: entry["username"].to_s,
        password: entry["password"].to_s, answers: answers_in(entry), account: account_in(entry))
    end
    private_class_method :secret_entry

    def self.require_screen_metadata(origin)
      raise Error, SCREEN_METADATA_UNAVAILABLE unless URI.parse(origin.to_s).scheme == "https"
    rescue URI::InvalidURIError
      raise Error, SCREEN_METADATA_UNAVAILABLE, cause: nil
    end
    private_class_method :require_screen_metadata

    # How long the id a name was found at is kept. An id never changes while
    # its entry exists, and each read is still made as the holder's own user,
    # so the vault still decides what is shared. A day bounds how long the id
    # of a deleted or renamed entry lingers before it is dropped anyway.
    ENTRY_ID_KEPT = 1.day

    # sign_in(holder, find_by_name(holder, name).id), without listing the whole
    # vault each time: the entry's id, and nothing else, is kept per holder
    # and name. The vault answers an entry deleted or no longer shared as it
    # does any failure, so a kept id that fails, or now names another entry,
    # is dropped and the name looked up once more; an outage fails that
    # lookup too, and its error is the one raised.
    def self.sign_in_by_name(holder, name)
      key = [ "vault-entry-id", holder.class.name, holder&.id, name.to_s.downcase ]
      if (id = Rails.cache.read(key))
        entry = begin
          sign_in(holder, id, report: false)
        rescue Error
          nil
        end
        return entry if entry&.name&.casecmp?(name.to_s)
        Rails.cache.delete(key)
      end
      sign_in(holder, find_by_name(holder, name).id).tap { Rails.cache.write(key, it.id, expires_in: ENTRY_ID_KEPT) }
    end

    # The first "Account: ..." line of the entry's description. A
    # password-and-description entry encrypts its description with the
    # password, so go-passbolt-cli's get (0.5.3) prints it under "secret", and
    # at the top too when the metadata's own is blank.
    def self.account_in(entry)
      description = entry.dig("secret", "description").presence || entry["description"]
      description.to_s.each_line.filter_map { it[/\A\s*account\s*:(.*)/i, 1]&.strip.presence }.first
    end

    # Security questions as Passbolt keeps them, as custom fields: each one's
    # name (the question) in the entry's metadata and its value (the answer)
    # in its secret, the two halves matched by id. Either may be kept on the
    # other side, as Passbolt allows.
    def self.answers_in(entry)
      secrets = Array(entry.dig("secret", "custom_fields")).index_by { it["id"] }
      Array(entry.dig("metadata", "custom_fields")).filter_map do |field|
        secret = secrets[field["id"]] || {}
        question = (field["metadata_key"].presence || secret["secret_key"]).to_s
        answer = (secret["secret_value"].presence || field["metadata_value"]).to_s
        { "question" => question, "answer" => answer } if question.present? && answer.present?
      end
    end

    # A sign-in a person typed for the agents (Tool::AskForSignIn), owned by
    # the agents' user. go-passbolt-cli takes a new password only as an
    # argument, so passbolt-save (passbolt-save/main.go, built into the image)
    # creates it from standard input instead. A secure form (SignInLink) may
    # add an account and security answers, each {question, answer}.
    def self.save(agent, name:, address:, username:, password:, account: nil, answers: [], report: true)
      raise Error.new("A sign-in called #{name} is already saved; ask someone to change it in the password manager.",
        report_context: { operation: "save", reason: "already_saved" }) if
        sign_ins(agent, report:).any? { it.name.casecmp?(name.to_s) }
      input = { name: name.to_s, uri: address.to_s, username: username.to_s, password: password.to_s,
        account: account.to_s.squish.presence, answers: answers.presence }.compact
      execute(agent, "passbolt-save", input: input.to_json, operation: "save")
    end

    # A sign-in someone outside typed into an empty entry (SignInLink).
    # passbolt-save's fill mode reads it on standard input, refuses an entry
    # that already has a password, puts the account in the entry's encrypted
    # description as the line account_in reads, and encrypts the secret again
    # for everyone the entry is shared with. Security answers, each
    # {question, answer}, join its custom fields, as answers_in reads them.
    def self.fill(agent, id, username:, password:, account: nil, answers: [])
      input = { id: id.to_s, username: username.to_s, password: password.to_s, account: account.to_s.squish, answers: answers.presence }
      execute(agent, "passbolt-save", "fill", input: input.compact.to_json, operation: "fill")
    end

    # Updates an existing saved sign-in in place, keeping its existing sharing
    # and permissions. Called only from the signed-in person's secure form
    # (Conversations::Invocations::SignInsController); SignInLink and agents
    # never call this.
    def self.update(agent, id, username:, password:, account: nil, answers: [])
      input = { id: id.to_s, username: username.to_s, password: password.to_s,
        account: account.to_s.squish.presence, answers: answers.presence }.compact
      execute(agent, "passbolt-save", "update", input: input.to_json, operation: "update")
    end

    # The server and user every call reaches the vault with: the first whole
    # pair of the agent's own, its workspace's (Workspace::VaultUser) and the
    # install's, on the workspace's own server if it names one, otherwise on
    # the install's. A workspace with its own server is never read on the
    # install's or as the install's user, so with no pair of its own (or its
    # agent's) it refuses. A workspace may ask for itself, for what no one
    # agent holds (a connector's app).
    def self.connection_for(agent)
      workspace = agent.is_a?(Workspace) ? agent : agent&.workspace
      owner = [ agent, workspace ].compact.uniq.find { it.passbolt_private_key.present? && it.passbolt_passphrase.present? }
      workspace_server = workspace&.passbolt_url.presence
      if workspace_server && !owner
        raise MissingVaultUser, "#{workspace}'s own password manager has no user set, so nothing is read from it or any other."
      end

      user = owner ? [ owner.passbolt_private_key, owner.passbolt_passphrase ] : [ setting(:private_key), setting(:passphrase) ]
      # A fallback can have identical settings without being the same binding.
      user_source = owner ? [ owner.class, owner.id ] : :install
      server_source = workspace_server ? [ Workspace, workspace.id ] : :install
      [ workspace_server || url, *user, user_source, server_source ]
    end
    private_class_method :connection_for

    # connection_for, its workspace's own server resolved first, before every
    # call: a public name checked when it was saved may lead to this server or
    # its private network since (McpServer::Address). The install's own,
    # inside by design, is not a workspace's to name.
    def self.reachable_connection_for(agent)
      workspace = agent.is_a?(Workspace) ? agent : agent&.workspace
      connection_for(agent).tap do |origin, *|
        McpServer::Address.public_address(URI.parse(origin).host.to_s) if workspace&.passbolt_url.present?
      end
    rescue McpServer::Address::Refused => refused
      raise Error, "#{workspace}'s own password manager was not called: #{refused.message}.", cause: nil
    end
    private_class_method :reachable_connection_for

    def self.read(agent, operation, id: nil, connection: reachable_connection_for(agent), report: true, **screen_options)
      origin, key, passphrase = connection
      raise Error, "Saved sign-ins are not set up here." if [ origin, key, passphrase ].any?(&:blank?)

      case URI.parse(origin).scheme
      when "https"
        Native.call(origin:, key: key.to_s.gsub("\\n", "\n"), passphrase:, operation:, id:, internal_hosts: internal_hosts(origin), report:, **screen_options)
      when "http"
        case operation
        when "list"
          run(agent, "list", "resource", "--column", "id", "--column", "name", "--column", "uri")
        when "read"
          run(agent, "get", "resource", "--id", id)
        else
          raise Error, SCREEN_METADATA_UNAVAILABLE
        end
      else
        raise Error, "The password manager could not be reached."
      end
    rescue URI::InvalidURIError
      raise Error, "The password manager could not be reached.", cause: nil
    end
    private_class_method :read

    def self.run(agent, *arguments)
      raise ArgumentError, "A secret goes to the password manager on standard input, never in its arguments." if
        arguments.any? { it.to_s.match?(SECRET_FLAG) }
      json = ANSWERS_IN_JSON.include?(arguments.first)
      execute(agent, "passbolt", *arguments, *("--json" if json), "--mfaMode", "none", "--timeout", "#{TIMEOUT}s", json:)
    end
    private_class_method :run

    def self.execute(agent, *command, input: "", json: true, operation: nil)
      origin, key, passphrase = reachable_connection_for(agent)
      raise Error.new("Saved sign-ins are not set up here.", report_context: { operation:, reason: "not_configured" }.compact) if [ origin, key, passphrase ].any?(&:blank?)
      Dir.mktmpdir("passbolt") do |home|
        output, status = Open3.capture2(environment(home, origin, key, passphrase), *command, stdin_data: input,
          unsetenv_others: true, err: File::NULL)
        raise Error.new("The password manager could not be reached.", report_context: { operation:, exit_status: status.exitstatus }.compact) unless status.success?
        JSON.parse(output) if json
      end
    rescue Errno::ENOENT => error
      raise Error.new("The password manager's command is not installed.", report_context: { operation:, error_class: error.class.name }.compact)
    rescue Errno::EACCES, Errno::ENOEXEC => error
      raise Error.new("The password manager's command could not be run.", report_context: { operation:, error_class: error.class.name }.compact)
    rescue JSON::ParserError => error
      raise Error.new("The password manager answered with something unreadable.", report_context: { operation:, error_class: error.class.name }.compact)
    end
    private_class_method :execute

    # Its configuration file would live under XDG_CONFIG_HOME; a fresh, empty
    # folder per call means only these settings apply. PATH is the app's own,
    # so the command is found where the app finds it (not a secret). Kamal passes a
    # multi-line secret with its newlines escaped, and an armored key cannot
    # be read on one line, so a literal \n is a newline again.
    def self.environment(home, origin, private_key, passphrase)
      { **ENV.slice("PATH"), "HOME" => home, "XDG_CONFIG_HOME" => home, "SERVERADDRESS" => origin, "INTERNAL_HOSTS" => internal_hosts(origin),
        "USERPRIVATEKEY" => private_key.to_s.gsub("\\n", "\n"), "USERPASSWORD" => passphrase }
    end
    private_class_method :environment

    # The hosts inside the install the vault's Go code may still connect to
    # (passbolt-save/vaultdial): those the operator lists for connectors
    # (McpServer::InternalHosts), and the install's own server, which the
    # operator set too, when it is the one called. Go refuses any other
    # connection that lands inside as it connects, so a name that passed
    # Rails' check cannot be rebound inside before the connection is made.
    def self.internal_hosts(origin)
      own = URI.parse(origin) if origin == url
      [ *McpServer::InternalHosts.listed.map { it.compact.join(":") }, ("#{own.hostname}:#{own.port}" if own&.hostname) ].compact.join(",")
    end
    private_class_method :internal_hosts
  end
end
