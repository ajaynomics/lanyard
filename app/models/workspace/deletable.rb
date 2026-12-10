module Workspace::Deletable
  extend ActiveSupport::Concern

  IDENTITY_COLUMNS = %w[ id name personal created_at updated_at ].freeze

  def deletable? = empty_for_deletion?(memberships.owner.first)

  def deletion_confirmation(by:, verified_email:)
    if (membership = deletion_owner(by, verified_email)) && empty_for_deletion?(membership)
      deletion_verifier.generate(deletion_version(membership), expires_in: 15.minutes)
    end
  end

  def destroy_if_empty(by:, verified_email:, confirmation:, confirm_name:)
    # The workspace lock does not serialize updates to an existing membership
    # on PostgreSQL. Lock both before checking the confirmation or emptiness.
    with_lock(requires_new: true) do
      membership = deletion_owner(by, verified_email, lock: true) or raise ActiveRecord::RecordNotFound
      next false unless confirmation.is_a?(String) && confirm_name == name &&
        deletion_verifier.verified(confirmation) == deletion_version(membership) && empty_for_deletion?(membership)

      membership.destroy!
      # Skip workspace destroy callbacks so they cannot remove other workspace data.
      # The database removes the approval history with the workspace row.
      delete
      true
    end
  end

  private
    def deletion_owner(person, verified_email, lock: false)
      owners = memberships.owner
      membership = (lock ? owners.lock : owners).find_by(user: person)
      # In single-owner mode, another admitted email can use the owner's account
      # without being the owner who may delete their workspace.
      membership if membership && membership.user.email&.casecmp?(verified_email.to_s) && Admission.admits?(verified_email)
    end

    def empty_for_deletion?(membership)
      persisted? && !personal? && default_workspace_settings? && membership.present? &&
        membership.sole_contact_id.nil? && membership.phone_number.nil? && !memberships.where.not(id: membership.id).exists? &&
        !workspace_records? && !retained_workspace_references?(membership)
    end

    def default_workspace_settings?
      self.class.column_defaults.except(*IDENTITY_COLUMNS).all? do |column, default|
        if self.class.encrypted_attributes.include?(column.to_sym)
          # A database default can be a plain value. Stored ciphertext is
          # still configuration, even if it decrypts to that value.
          read_attribute_before_type_cast(column) == self.class.columns_hash.fetch(column).default
        else
          self[column] == default
        end
      end
    end

    def workspace_records?
      [ agents, agent_setups, invitations, mcp_servers, install_connectors, model_usages,
        campfire_rooms, contact_routes, revisions, proposals, saved_sign_in_grants ].any?(&:exists?) ||
        Workspace::Import.exists?(workspace_id: id) || # tenancy-ok: only this workspace's import
        Workspace::MailDomain.exists?(workspace_id: id) # tenancy-ok: only this workspace's mail domain
    end

    def retained_workspace_references?(membership)
      membership.notification_preferences.exists? ||
        Workspace.exists?(payer_id: id) || # tenancy-ok: other workspaces that bill to this workspace prevent deletion
        ModelUsage.exists?(payer_id: id) || # tenancy-ok: other workspaces' billed usage must retain its payer
        Agent::Revision.exists?(instruction_workspace_id: id) || # tenancy-ok: retained approval provenance prevents deletion
        # Check the pending reference first: the accepted report takes its place.
        Agent::VoiceCall.exists?(pending_report_workspace_id: id) || # tenancy-ok: an in-flight answer retains this workspace
        Agent::VoiceCall::Report.exists?(workspace_id: id) || # tenancy-ok: retained reports can outlast the agent's tenure here
        Agent::VoiceCall.exists?(matched_workspace_id: id) || # tenancy-ok: retained caller provenance prevents deletion
        Agent::VoiceCall.exists?(matched_membership_id: membership.id) # tenancy-ok: retained caller provenance prevents membership deletion
    end

    def deletion_version(membership)
      [ cache_key_with_version, name, membership.cache_key_with_version, membership.user_id ]
    end

    def deletion_verifier = Rails.application.message_verifier(:empty_workspace_deletion)
end
