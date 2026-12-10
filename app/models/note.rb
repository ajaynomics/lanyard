class Note < ApplicationRecord
  # Sealed on every write; a row from before reads as plaintext (EncryptsContent).
  encrypts :body
  encrypts_content :key, deterministic: true

  belongs_to :agent
  broadcasts_refreshes_to :agent

  # The index cannot see that a sealed key and a plaintext one are the same.
  validates :key, presence: true, length: { maximum: 64 }, format: { with: /\A[\w.-]+\z/ }, uniqueness: { scope: :agent_id }
  validates :body, presence: true, length: { maximum: 16_384 }

  def self.remember(key, body)
    find_or_initialize_by(key: key).tap { it.update!(body: body) }
  end
end
