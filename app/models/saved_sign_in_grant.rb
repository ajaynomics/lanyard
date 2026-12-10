# Authority to fill one already-shared item on one HTTPS origin, not to
# access the vault or fill anything else. The owner who gave it must still own
# the workspace when it is used.
class SavedSignInGrant < ApplicationRecord
  belongs_to :workspace
  belongs_to :agent
  belongs_to :grantor, class_name: "User"

  encrypts_content :item_name
  self.filter_attributes += %i[ vault_scope vault_item_id saved_site_origin ]

  def self.owner_session?(agent, user, verified_email)
    owner = agent.workspace.owner
    owner && user == owner && verified_email.is_a?(String) && verified_email.casecmp?(owner.email.to_s) && Admission.admits?(verified_email)
  end
end
