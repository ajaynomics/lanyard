# Signing out of a Google connector, or removing it, seals its sign-in and
# asks GoogleGrantRevokeJob after commit to end its grant at Google when no
# other sign-in (by the same person or another person on the same Google
# account) still shares it. The token is erased here either way.
module McpServer::GoogleRevocation
  extend ActiveSupport::Concern

  included do
    before_destroy :hold_google_revocation
    after_commit :revoke_at_google, if: -> { @google_revocation }
    after_rollback { @google_revocation = nil }
  end

  private
    def hold_google_revocation
      @google_revocation = GoogleGrantRevokeJob.seal(self) if google && oauth_tokens&.dig("refresh_token").present?
    end

    def revoke_at_google
      sealed, @google_revocation = @google_revocation, nil
      GoogleGrantRevokeJob.perform_later(sealed)
    end
end
