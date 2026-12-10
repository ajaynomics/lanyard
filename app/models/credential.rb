# A model sign-in or API key of someone's own: a Claude or ChatGPT sign-in, or
# an Anthropic or OpenAI key. It belongs to a person, a workspace or one
# agent; Agent#thinking_credential_for picks the nearest that suits a model,
# and the sidecar sends that model's requests on it instead of the install's
# (Sidecar::AccessesController). The key is sealed in `secret` and never
# shown back, only its last four characters.
class Credential < ApplicationRecord
  # Which models each kind runs, by the route's provider (ModelCatalog::PROVIDERS).
  CLAUDE = %w[ anthropic anthropic-api ].freeze
  GPT = %w[ openai openai-codex openai-chatgpt ].freeze
  KINDS = {
    "claude_sub" => { name: "Claude sign-in", runs: CLAUDE, format: /\Ask-ant-oat/,
                      wrong: "That doesn’t look like a Claude token. It starts with sk-ant-oat." },
    "anthropic_key" => { name: "Claude API key", runs: CLAUDE, format: /\Ask-ant-(?!oat|ort)/,
                         wrong: "That doesn’t look like a Claude API key. It starts with sk-ant-." },
    "chatgpt_sub" => { name: "ChatGPT sign-in", runs: GPT, format: /\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z/ },
    "openai_key" => { name: "OpenAI API key", runs: GPT, format: /\Ask-(?!ant-)/ }
  }.freeze
  OWNERS = %w[ User Workspace Agent ].freeze

  belongs_to :owner, polymorphic: true

  enum :kind, KINDS.keys.index_by(&:itself), validate: true

  scope :thinking, -> { order(:id) }

  serialize :secret, coder: JSON
  encrypts :secret, support_unencrypted_data: false
  self.filter_attributes += %i[ secret ]

  normalizes :name, with: -> { it.squish }

  validates :owner_type, inclusion: { in: OWNERS }
  validates :name, presence: true, length: { maximum: 100 }, uniqueness: { scope: %i[ owner_type owner_id kind ] }
  validate :key_is_its_kinds

  # The kinds that run a model, by its route (anthropic/claude-opus-5-5); none for the AI gateway's or a stand-in's.
  def self.kinds_for(model) = KINDS.select { |_, kind| kind[:runs].include?(model.to_s.split("/").first) }.keys

  def self.named(kind) = KINDS.dig(kind, :name)

  def key = secret.is_a?(Hash) ? secret["key"] : nil

  def hint = key.to_s.last(4)

  def inspect = "#<Credential #{id} #{kind} #{owner_type}/#{owner_id} #{name.inspect}>"

  private
    def key_is_its_kinds
      format = KINDS.dig(kind, :format)
      wrong = KINDS.dig(kind, :wrong) || "That doesn’t look like a #{self.class.named(kind) || "key"}."
      errors.add(:base, wrong) unless format && key.is_a?(String) &&
        key.match?(/\A[\x21-\x7e]{20,4096}\z/) && key.match?(format)
    end
end
