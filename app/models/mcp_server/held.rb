# A connector whose person is no longer a member of its workspace (#113).
# Derived from workspace_memberships (no column or backfill): install connectors
# belong to the install and are never held; any member's connector goes off while
# they are out and works again as soon as they rejoin.
module McpServer::Held
  extend ActiveSupport::Concern

  MEMBER_SQL = "EXISTS (SELECT 1 FROM workspace_memberships WHERE workspace_memberships.workspace_id = mcp_servers.workspace_id AND workspace_memberships.user_id = mcp_servers.user_id)".freeze
  # Columns the app writes to settle an in-flight token renewal or record its
  # outcome; a held connector still accepts those, and refuses every other edit.
  BOOKKEEPING_COLUMNS = %w[ oauth_tokens refresh_claim refresh_claimed_at refresh_error sign_in_needed ].freeze
  # Revoking its Gmail grant (GmailGrant#clear_gmail_grant!, as a moved agent's) only takes access away, so a held
  # connector takes that too: off, signed out, and the grant marked revoked.
  REVOCATION_COLUMNS = %w[ gmail_grant enabled oauth_pending oauth_state ].freeze

  included do
    scope :held, -> { where(install: nil).where.not(user_id: nil).where("NOT #{MEMBER_SQL}") }
    scope :not_held, -> { where("mcp_servers.install IS NOT NULL OR mcp_servers.user_id IS NULL OR #{MEMBER_SQL}") }
    scope :on, -> { where(enabled: true).not_held }
    validate :kept_as_left, on: :update, if: :held?
  end

  def held?(member_user_ids: nil)
    return false unless install.nil? && user_id.present? && workspace.present?
    return !member_user_ids.include?(user_id) if member_user_ids

    !workspace.memberships.exists?(user_id: user_id)
  end

  def on?(member_user_ids: nil) = enabled? && !held?(member_user_ids:)

  # Held, only the workspace's owner deletes it; otherwise any member does.
  def deletable_by?(person) = !held? || workspace.owner == person

  def refuse_while_held
    raise McpServer::Unreachable, "#{name} is off: #{user} left #{workspace}." if held?
  end

  private
    def kept_as_left
      kept = revoking? ? BOOKKEEPING_COLUMNS + REVOCATION_COLUMNS : BOOKKEEPING_COLUMNS
      errors.add(:base, "#{name} is off until #{user} is back in #{workspace}") if (changed - kept).any?
    end

    def revoking? = !enabled? && oauth_tokens.nil? && oauth_pending.nil? && oauth_state.nil? && gmail_grant&.key?("revoked_at")
end
