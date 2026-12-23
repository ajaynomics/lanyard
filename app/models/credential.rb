require "net/http"

# A model sign-in or API key of someone's own: a Claude or ChatGPT sign-in, an
# Anthropic or OpenAI key, or an AI gateway's address and key, which runs
# Claude's models by the gateway's routes (agent/ai-gateway.mjs). It belongs to a person, a workspace or one
# agent; Agent#thinking_credential_for picks the nearest that suits a model,
# and the sidecar sends that model's requests on it instead of the install's
# (Sidecar::AccessesController). The key is sealed in `secret` and never
# shown back, only its last four characters.
class Credential < ApplicationRecord
  # Each kind's `name` is its label, where it starts a line (the Models page's
  # row); its `phrase`, the words for it mid-sentence ("Removed your gateway.").
  # Both come from the kind, never the stored `name`: a row saved before a
  # rename ("AI gateway") reads as its kind does today. A kind the Models page
  # offers has its save flash too: `saved` for the office, `saved_for` for one
  # assistant (Workspaces::CredentialsController#saved).
  # Which models each kind runs, by the route's provider (ModelCatalog::PROVIDERS).
  CLAUDE = %w[ anthropic anthropic-api ].freeze
  GPT = %w[ openai openai-codex openai-chatgpt ].freeze
  # The gateway's routes, by the Claude model each serves; the sidecar's list too (agent/ai-gateway.mjs).
  GATEWAY_MODELS = JSON.parse(Rails.root.join("config/gateway-models.json").read).freeze
  # Route prefix for a workspace's own gateway's fetched models, kept separate from the install's `gateway/` routes (AiGateway).
  OWN_GATEWAY_PROVIDER = "own-gateway".freeze
  KINDS = {
    "claude_sub" => { name: "Claude sign-in", phrase: "Claude plan", runs: CLAUDE, format: /\Ask-ant-oat/,
                      wrong: "That doesn’t look like a Claude token. It starts with sk-ant-oat.",
                      saved: "Saved. Your Claude plan now runs Claude models for your office, from the next message. An assistant with its own Claude plan, key or gateway keeps that.",
                      saved_for: "Saved. %{agent} uses your Claude plan for Claude models from the next message." },
    "anthropic_key" => { name: "Claude API key", phrase: "Claude API key", runs: CLAUDE, format: /\Ask-ant-(?!oat|ort)/,
                         wrong: "That doesn’t look like a Claude API key. It starts with sk-ant-.",
                         saved: "Saved. Your Claude API key now runs Claude models for your office, from the next message. An assistant with its own Claude plan, key or gateway keeps that.",
                         saved_for: "Saved. %{agent} uses your Claude API key for Claude models from the next message." },
    "chatgpt_sub" => { name: "ChatGPT sign-in", phrase: "ChatGPT plan", runs: GPT, format: /\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z/ },
    "openai_key" => { name: "OpenAI API key", phrase: "OpenAI API key", runs: GPT, format: /\Ask-(?!ant-)/ },
    # Any printable key 8 to 512 long, the sidecar's rule for a gateway's (gatewaySettings).
    "gateway" => { name: "Gateway", phrase: "gateway", runs: CLAUDE, serves: GATEWAY_MODELS.values, format: //, length: 8..512,
                   wrong: "That doesn’t look like a gateway key.",
                   saved: "Saved. Your gateway now runs the Claude models it serves for your office, from the next message. An assistant with its own Claude plan, key or gateway keeps that.",
                   saved_for: "Saved. %{agent} uses your gateway for the Claude models it serves from the next message." }
  }.freeze
  # What a saved one says on the Models page while an assistant's models run on it
  # (Agent#credentials_in_use), in the approved words, by its kind.
  IN_USE = { "claude_sub" => "In use for Claude models", "anthropic_key" => "In use for Claude models",
             "gateway" => "In use for the Claude models it serves", "openai_key" => "In use for GPT models" }.freeze
  # A Claude plan's or key's beside a gateway in use: one is only where the gateway was saved after
  # it, on the same page (Credential.thinking, newest first; Agent#thinking_credential_for, the
  # assistant's own before its office's), so it runs only the Claude models the gateway doesn't serve.
  IN_USE_BESIDE_GATEWAY = { "claude_sub" => "In use for Claude models the gateway doesn’t serve",
                            "anthropic_key" => "In use for Claude models the gateway doesn’t serve" }.freeze
  OWNERS = %w[ User Workspace Agent ].freeze

  belongs_to :owner, polymorphic: true

  enum :kind, KINDS.keys.index_by(&:itself), validate: true

  # The one saved last first: saving a kind replaces its row (Workspaces::CredentialsController#create).
  scope :thinking, -> { order(id: :desc) }

  serialize :secret, coder: JSON
  encrypts :secret, support_unencrypted_data: false
  self.filter_attributes += %i[ secret ]

  normalizes :name, with: -> { it.squish }
  before_validation :normalize_gateway_base_url, if: :gateway?

  validates :owner_type, inclusion: { in: OWNERS }
  validates :name, presence: true, length: { maximum: 100 }, uniqueness: { scope: %i[ owner_type owner_id kind ] }
  validate :key_is_its_kinds
  validate :base_url_is_a_gateways, if: :gateway?

  # The kinds that run a model, by its route (anthropic/claude-opus-5-5); none for the AI gateway's or a stand-in's.
  # A kind that serves only some models (a gateway) runs only those.
  def self.kinds_for(model)
    provider, id = model.to_s.split("/", 2)
    return %w[ gateway ] if provider == OWN_GATEWAY_PROVIDER && id.present?
    KINDS.select { |_, kind| kind[:runs].include?(provider) && kind.fetch(:serves, [ id ]).include?(id) }.keys
  end

  # Credentials across an ordered list of owners (e.g. agent, workspace, owner) in one query,
  # sorted by owner precedence then newest first.
  def self.for_owners(owners)
    persisted = owners.compact.select(&:persisted?)
    return [] if persisted.empty?
    order = persisted.each_with_index.to_h { |owner, i| [ [ owner.class.base_class.name, owner.id ], i ] }
    persisted.map { it.credentials.thinking }.reduce(:or).to_a
      .sort_by { |cred| [ order.fetch([ cred.owner_type, cred.owner_id ], persisted.size), -cred.id ] }
  end

  def self.named(kind) = KINDS.dig(kind, :name)

  def label = self.class.named(kind)

  def phrase = KINDS.dig(kind, :phrase)

  def in_use = IN_USE[kind]

  # What it says among the credentials `in_use` (Agent#credentials_in_use).
  def in_use_among(in_use) = (IN_USE_BESIDE_GATEWAY[kind] if in_use.any?(&:gateway?)) || IN_USE[kind]

  def saved
    if gateway? && (model_name = verified_gateway_model_name)
      "Saved. Your assistants now run on #{model_name} through your gateway, from the next message."
    else
      KINDS.dig(kind, :saved)
    end
  end

  def saved_for(agent)
    if gateway? && (model_name = verified_gateway_model_name)
      "Saved. #{agent.name} now runs on #{model_name} through your gateway, from the next message."
    else
      format(KINDS.dig(kind, :saved_for), agent: agent.name)
    end
  end

  def key = secret.is_a?(Hash) ? secret["key"] : nil

  # A gateway's address, sealed with its key: each turn goes to {base_url}/v1/messages.
  def base_url = secret.is_a?(Hash) ? secret["base_url"] : nil

  def verified_gateway_model = gateway? && secret.is_a?(Hash) ? secret["verified_model"].presence : nil

  def verified_gateway_model_name = verified_gateway_model && ModelCatalog.plain_name(verified_gateway_model)

  def enabled_gateway_only? = gateway? && secret.is_a?(Hash) && secret["enabled_gateway_only"] == true

  def hint = key.to_s.last(4)

  # Cached model ids fetched from GET {base_url}/v1/models, falling back to
  # config/gateway-models.json's fixed routes when uncached, empty, or failed.
  # Includes the save-verified model id if it isn't already listed.
  def gateway_model_ids
    return [] unless gateway?
    cached = secret.is_a?(Hash) ? secret["models"] : nil
    list = cached.is_a?(Array) && cached.any? && cached.all? { it.is_a?(String) && it.present? } ? cached : GATEWAY_MODELS.keys
    verified = verified_gateway_model
    verified && !list.include?(verified) ? [ verified, *list ] : list
  end

  def gateway_models_fetched?
    gateway? && secret.is_a?(Hash) && secret["models"].is_a?(Array) && secret["models"].any?
  end

  def gateway_route_for(model)
    return unless gateway?
    provider, id = model.to_s.split("/", 2)
    return unless id.present?
    return id if provider == OWN_GATEWAY_PROVIDER && gateway_model_ids.include?(id)
    return unless CLAUDE.include?(provider)
    gateway_model_ids.find { GATEWAY_MODELS[it] == id || it == id || it.end_with?("/#{id}") }
  end

  # Whether a request for this model would go out on it (Agent#thinking_credential_for).
  def runs?(model) = Credential.kinds_for(model).include?(kind) && serves_gateway_model?(model)

  def serves_gateway_model?(model) = !gateway? || gateway_route_for(model).present?

  GATEWAY_OPEN_TIMEOUT = 5
  GATEWAY_READ_TIMEOUT = 10
  GATEWAY_PREFERRED_MODELS = %w[ claude-opus-5-6 claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5 ].freeze
  GATEWAY_CHECK_TOOLS = [ { name: "ping", description: "Check gateway tool support.", input_schema: { type: "object", properties: {} } } ].freeze
  GATEWAY_MODEL_ID = /\A[A-Za-z0-9_.\/:-]{1,200}\z/
  GATEWAY_PATH_SEGMENT = /\A[A-Za-z0-9._~-]+\z/
  GATEWAY_PATH_LIMIT = 256
  # Matches agent/ai-gateway.mjs NOT_PUBLIC ranges beyond McpServer::Address.internal?.
  GATEWAY_NON_PUBLIC = [
    IPAddr.new("192.0.0.0/24"), IPAddr.new("198.18.0.0/15"), IPAddr.new("224.0.0.0/4"), IPAddr.new("240.0.0.0/4"),
    IPAddr.new("::/96"), IPAddr.new("ff00::/8"), IPAddr.new("64:ff9b::/96"), IPAddr.new("2002::/16")
  ].freeze
  private_constant :GATEWAY_OPEN_TIMEOUT, :GATEWAY_READ_TIMEOUT, :GATEWAY_PREFERRED_MODELS, :GATEWAY_CHECK_TOOLS,
                   :GATEWAY_MODEL_ID, :GATEWAY_PATH_SEGMENT, :GATEWAY_PATH_LIMIT, :GATEWAY_NON_PUBLIC

  # Why a gateway won't take a key, in the Models page's words (#gateway_refusal).
  GATEWAY_UNREACHABLE = "We couldn’t reach your gateway. Check the address and try again.".freeze
  GATEWAY_NOT_ONE = "That address answered, but it isn’t an AI gateway we can use. Check it and try again.".freeze
  GATEWAY_NO_MODEL = "None of our Claude models answered on this gateway. Check which Claude models it serves and try again.".freeze

  def self.gateway_refused
    "Your gateway refused this key. Acorn sends it in the header named #{AiGateway.header}. Check that your gateway accepts it there."
  end

  # Why a gateway won't do for this key, or nil when it may be saved (Workspaces::CredentialsController#create).
  # Its list of models gives their names, kept for saving; a short real message (max_tokens: 1, top-level effort,
  # and one small tool) decides, trying current_model then Opus 5.6, Opus 5.5, Sonnet 5.5, Haiku 5.5 on unknown models.
  def gateway_refusal(current_model: nil)
    return unless gateway?
    ids = fetch_gateway_models
    refusal, working = gateway_message_refusal(gateway_check_models(ids, current_model: current_model))
    persist_gateway_check(ids.presence, working) unless refusal
    refusal
  end

  def refresh_gateway_models!
    return [] unless gateway?
    ids = fetch_gateway_models
    if ids.any?
      persist_gateway_models(ids)
      ids
    else
      persist_gateway_models(nil)
      GATEWAY_MODELS.keys
    end
  end

  def inspect = "#<Credential #{id} #{kind} #{owner_type}/#{owner_id} #{name.inspect}>"

  private
    def normalize_gateway_base_url
      return unless secret.is_a?(Hash) && secret["base_url"].is_a?(String)
      raw = secret["base_url"].strip
      return if raw.empty? || raw.include?("://")
      self.secret = secret.merge("base_url" => "https://#{raw}")
    end

    def persist_gateway_check(ids, working)
      next_secret = ids ? secret.merge("models" => ids) : secret.except("models")
      next_secret = working ? next_secret.merge("verified_model" => working) : next_secret.except("verified_model")
      return if next_secret == secret
      persisted? ? update!(secret: next_secret) : self.secret = next_secret
    end

    def persist_gateway_models(ids)
      next_secret = ids ? secret.merge("models" => ids) : secret.except("models")
      return if next_secret == secret
      persisted? ? update!(secret: next_secret) : self.secret = next_secret
    end

    def gateway_check_models(ids, current_model: nil)
      provider, rest = current_model.to_s.split("/", 2)
      current_raw = rest if provider == OWN_GATEWAY_PROVIDER && rest.present?
      current_short = if current_raw
        current_raw.split("/").last
      elsif CLAUDE.include?(provider) && rest.present?
        rest
      end
      preferred = [ current_short, *GATEWAY_PREFERRED_MODELS ].compact.uniq

      if ids.any?
        ordered = []
        ordered << current_raw if current_raw && ids.include?(current_raw)
        preferred.each do |wanted|
          ordered.concat(ids.select { it == wanted || GATEWAY_MODELS[it] == wanted || it.end_with?("/#{wanted}") })
        end
        ordered.concat(ids.grep(/claude/i))
        ordered.concat(ids)
        ordered.uniq.first(5)
      else
        candidates = []
        candidates << current_raw if current_raw
        preferred.each do |wanted|
          candidates << (GATEWAY_MODELS.key(wanted) || "bedrock/#{wanted}")
          candidates << wanted
        end
        candidates.uniq
      end
    end

    def fetch_gateway_models
      unless gateway_address?
        Rails.logger.warn("Gateway models fetch failed: invalid gateway address")
        return []
      end
      uri = gateway_uri("models")
      response = gateway_request(uri, Net::HTTP::Get.new(uri.request_uri, { AiGateway.header => key, "Accept" => "application/json" }))
      unless response.is_a?(Net::HTTPSuccess)
        Rails.logger.warn("Gateway models fetch failed: HTTP #{response.code}")
        return []
      end
      if response["content-type"].to_s.match?(/text\/html/i)
        Rails.logger.warn("Gateway models fetch failed: HTML response")
        return []
      end
      ids = parse_gateway_models(response.body)
      Rails.logger.warn("Gateway models fetch failed: empty model list") if ids.empty?
      ids
    rescue JSON::ParserError, Net::HTTPExceptions, SocketError, SystemCallError, Timeout::Error,
           OpenSSL::SSL::SSLError, IOError, McpServer::Address::Refused, ArgumentError,
           Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error => error
      Rails.logger.warn("Gateway models fetch failed: #{error.class.name}")
      []
    end

    # Its status alone goes to the log, never its body, which could repeat the key.
    def gateway_message_refusal(models)
      uri = gateway_uri("messages")
      models.each do |model|
        request = Net::HTTP::Post.new(uri.request_uri, { AiGateway.header => key, "anthropic-version" => "2023-06-01",
                                                         "Content-Type" => "application/json", "Accept" => "application/json" })
        request.body = {
          model: model,
          max_tokens: 1,
          output_config: { effort: "low" },
          tools: GATEWAY_CHECK_TOOLS,
          messages: [ { role: "user", content: "hi" } ]
        }.to_json
        response = gateway_request(uri, request)
        outcome = gateway_answer_outcome(response)
        return [ nil, model ] if outcome == :ok
        next if outcome == :unknown_model

        Rails.logger.warn("Gateway key check refused: HTTP #{response.code}")
        return [ outcome, nil ]
      end
      Rails.logger.warn("Gateway key check refused: no model answered")
      [ GATEWAY_NO_MODEL, nil ]
    rescue Net::HTTPExceptions, SocketError, SystemCallError, Timeout::Error,
           OpenSSL::SSL::SSLError, IOError, McpServer::Address::Refused, ArgumentError => error
      Rails.logger.warn("Gateway key check refused: #{error.class.name}")
      [ GATEWAY_UNREACHABLE, nil ]
    rescue Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error => error
      Rails.logger.warn("Gateway key check refused: #{error.class.name}")
      [ GATEWAY_NOT_ONE, nil ]
    end

    # Only a real Claude 2xx message answer (type: "message", content array, model string)
    # proves the key and model work. 401/403 always refuses the key; 400 never proves a good
    # key (some gateways validate input before auth). 404 JSON and non-HTML 503 signal an
    # unknown model so the next candidate is tried.
    def gateway_answer_outcome(response)
      case response.code.to_i
      when 200..299 then claude_message?(response) ? :ok : GATEWAY_NOT_ONE
      when 401, 403 then self.class.gateway_refused
      when 300..399 then GATEWAY_NOT_ONE
      when 404 then json?(response) ? :unknown_model : GATEWAY_NOT_ONE
      when 503 then response["content-type"].to_s.match?(/text\/html/i) ? GATEWAY_UNREACHABLE : :unknown_model
      when 500..599 then GATEWAY_UNREACHABLE
      else GATEWAY_NOT_ONE
      end
    end

    def claude_message?(response)
      return false if response["content-type"].to_s.match?(/text\/html/i)
      parsed = JSON.parse(response.body.to_s)
      parsed.is_a?(Hash) && parsed["type"] == "message" && parsed["content"].is_a?(Array) &&
        parsed["model"].is_a?(String) && parsed["model"].present?
    rescue JSON::ParserError
      false
    end

    def json?(response)
      return false if response["content-type"].to_s.match?(/text\/html/i)
      JSON.parse(response.body.to_s)
      true
    rescue JSON::ParserError
      false
    end

    # Only over https, only to a public address, and never after a redirect, which Net::HTTP doesn't follow.
    def gateway_request(uri, request)
      address = resolve_public_gateway_address(uri.host)
      Net::HTTP.start(uri.host, uri.port, nil, use_ssl: true, ipaddr: address,
                      open_timeout: GATEWAY_OPEN_TIMEOUT, read_timeout: GATEWAY_READ_TIMEOUT, max_retries: 0) do |http|
        http.request(request)
      end
    end

    def gateway_uri(path)
      normalized = base_url.to_s.strip.sub(%r{/+\z}, "").sub(%r{/v1(?:/messages)?\z}, "")
      URI.parse("#{normalized}/v1/#{path}")
    end

    def resolve_public_gateway_address(host)
      addresses = McpServer::Address.resolver.call(host.delete("[]"))
      raise McpServer::Address::Refused, "no address" if addresses.empty?
      raise McpServer::Address::Refused, "non-public address" if addresses.any? { non_public_gateway_address?(it) }
      addresses.first
    end

    def non_public_gateway_address?(raw)
      return true if McpServer::Address.internal?(raw)
      parsed = IPAddr.new(raw)
      native = parsed.ipv4_mapped? || parsed.ipv4_compat? ? parsed.native : parsed
      GATEWAY_NON_PUBLIC.any? { it.include?(parsed) || it.include?(native) }
    rescue IPAddr::InvalidAddressError
      true
    end

    def parse_gateway_models(body)
      parsed = JSON.parse(body.to_s)
      entries = parsed.is_a?(Hash) ? (parsed["data"] || parsed["models"]) : nil
      Array(entries).filter_map do |entry|
        id = entry.is_a?(Hash) ? entry["id"] : (entry if entry.is_a?(String))
        trimmed = id.strip if id.is_a?(String)
        trimmed if trimmed&.match?(GATEWAY_MODEL_ID)
      end.uniq
    end
    def key_is_its_kinds
      format = KINDS.dig(kind, :format)
      wrong = KINDS.dig(kind, :wrong) || "That doesn’t look like a #{self.class.named(kind) || "key"}."
      length = KINDS.dig(kind, :length) || (20..4096)
      errors.add(:base, wrong) unless format && key.is_a?(String) &&
        key.match?(/\A[\x21-\x7e]+\z/) && length.cover?(key.length) && key.match?(format)
    end

    # The key goes only over https, to a host with a public name: never this
    # machine, an address, or a name only the install's own network knows,
    # which an owner could otherwise point the sidecar at.
    def base_url_is_a_gateways
      errors.add(:base, "That doesn’t look like a gateway address. It starts with https:// and names the gateway.") unless gateway_address?
    end

    def gateway_address?
      url = URI.parse(base_url.to_s)
      url.is_a?(URI::HTTPS) && public_name?(url.host.to_s.downcase) &&
        url.userinfo.nil? && url.query.nil? && url.fragment.nil? && gateway_path?(url.path)
    rescue URI::InvalidURIError
      false
    end

    def gateway_path?(path)
      return true if path.empty? || path == "/"
      return false if path.length > GATEWAY_PATH_LIMIT || path.include?("//")
      path.delete_prefix("/").delete_suffix("/").split("/", -1).all? { it.match?(GATEWAY_PATH_SEGMENT) && it != "." && it != ".." }
    end

    # An early refusal: the sidecar checks the address the name resolves to
    # where it connects (agent/ai-gateway.mjs publicOnlyDispatcher). Not a
    # bare or root-dotted name, not this machine's or a private network's
    # names, and not a number in any spelling (0x7f.0.0.1, 0177.0.0.1,
    # 2130706433), nor one written into a name (169.254.169.254.nip.io).
    PRIVATE_NAMES = %w[ .localhost .internal .local ].freeze

    def public_name?(host)
      host.include?(".") && !host.end_with?(".") && host != "localhost" && !host.end_with?(*PRIVATE_NAMES) &&
        !host.split(".").last.match?(/\A(0x\h*|\d+)\z/) && !host.match?(/(\A|[.-])\d{1,3}([.-]\d{1,3}){3}([.-]|\z)/) && !ip_address?(host)
    end

    def ip_address?(host)
      IPAddr.new(host.delete("[]"))
      true
    rescue IPAddr::Error
      false
    end
end
