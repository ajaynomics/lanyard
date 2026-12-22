# One line of an agent's memory, its one log: a
# note saved under a key, or that key forgotten. A line is only ever added;
# the last line for a key is what the key holds. Forgetting also blanks the
# key's earlier lines, so its words are left nowhere.
class MemoryLine < ApplicationRecord
  KINDS = %w[ note forget ].freeze
  # A line the log holds: a note no later line for its key passed over. Each
  # write stores the key's earlier lines in its own form, so a key sealed by a
  # sealing release still matches here as one key (EncryptsContent).
  CURRENT = "memory_lines.kind = 'note' AND NOT EXISTS (SELECT 1 FROM memory_lines later " \
    "WHERE later.agent_id = memory_lines.agent_id AND later.key = memory_lines.key AND later.id > memory_lines.id)".freeze

  # Sealed on every write, as a note's (EncryptsContent).
  encrypts :body
  encrypts_content :key, deterministic: true

  belongs_to :agent
  broadcasts_refreshes_to :agent

  validates :kind, inclusion: { in: KINDS }
  validates :key, presence: true, length: { maximum: 64 }, format: { with: /\A[\w.-]+\z/ }
  validates :body, presence: true, length: { maximum: 16_384 }, if: -> { kind == "note" }
  validates :body, absence: true, unless: -> { kind == "note" }

  def readonly? = persisted? || super

  def self.remember(key, body)
    where(key:).update_all(key:)
    create!(kind: "note", key:, body:)
  end

  def self.current = where(CURRENT)
end
