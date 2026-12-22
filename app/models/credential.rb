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

  def saved = KINDS.dig(kind, :saved)

  def saved_for(agent) = format(KINDS.dig(kind, :saved_for), agent: agent.name)

  def key = secret.is_a?(Hash) ? secret["key"] : nil

  # A gateway's address, sealed with its key: each turn goes to {base_url}/v1/messages.
  def base_url = secret.is_a?(Hash) ? secret["base_url"] : nil

  def hint = key.to_s.last(4)

  # Cached model ids fetched from GET {base_url}/v1/models, falling back to
  # config/gateway-models.json's fixed routes when uncached, empty, or failed.
  def gateway_model_ids
    return [] unless gateway?
    cached = secret.is_a?(Hash) ? secret["models"] : nil
    cached.is_a?(Array) && cached.any? && cached.all? { it.is_a?(String) && it.present? } ? cached : GATEWAY_MODELS.keys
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

  def serves_gateway_model?(model) = !gateway? || gateway_route_for(model).present?

  GATEWAY_OPEN_TIMEOUT = 5
  GATEWAY_READ_TIMEOUT = 10
  GATEWAY_MODEL_ID = /\A[A-Za-z0-9_.\/:-]{1,200}\z/
  # Matches agent/ai-gateway.mjs NOT_PUBLIC ranges beyond McpServer::Address.internal?.
  GATEWAY_NON_PUBLIC = [
    IPAddr.new("192.0.0.0/24"), IPAddr.new("198.18.0.0/15"), IPAddr.new("224.0.0.0/4"), IPAddr.new("240.0.0.0/4"),
    IPAddr.new("::/96"), IPAddr.new("ff00::/8"), IPAddr.new("64:ff9b::/96"), IPAddr.new("2002::/16")
  ].freeze
  private_constant :GATEWAY_OPEN_TIMEOUT, :GATEWAY_READ_TIMEOUT, :GATEWAY_MODEL_ID, :GATEWAY_NON_PUBLIC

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

    def persist_gateway_models(ids)
      next_secret = ids ? secret.merge("models" => ids) : secret.except("models")
      return if next_secret == secret
      persisted? ? update!(secret: next_secret) : self.secret = next_secret
    end

    def fetch_gateway_models
      unless gateway_address?
        Rails.logger.warn("Gateway models fetch failed: invalid gateway address")
        return []
      end
      uri = gateway_models_uri
      address = resolve_public_gateway_address(uri.host)
      header = AiGateway.header
      request = Net::HTTP::Get.new(uri.request_uri, { header => key, "Accept" => "application/json" })
      response = Net::HTTP.start(uri.host, uri.port, nil, use_ssl: true, ipaddr: address,
                                 open_timeout: GATEWAY_OPEN_TIMEOUT, read_timeout: GATEWAY_READ_TIMEOUT, max_retries: 0) do |http|
        http.request(request)
      end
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
           OpenSSL::SSL::SSLError, IOError, McpServer::Address::Refused, ArgumentError => error
      Rails.logger.warn("Gateway models fetch failed: #{error.class.name}")
      []
    end

    def gateway_models_uri
      normalized = base_url.to_s.strip.sub(%r{/+\z}, "").sub(%r{/v1\z}, "")
      URI.parse("#{normalized}/v1/models")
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
        url.userinfo.nil? && url.query.nil? && url.fragment.nil? && url.path.in?([ "", "/", "/v1", "/v1/" ])
    rescue URI::InvalidURIError
      false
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
