# Additive, rollback-safe columns and indexes for Telnyx profile/campaign split
# and message.finalized DLR failure handling:
# - telnyx_numbers.registered_at: nil after telnyx:profiles, stamped by telnyx:register
#   once the number is attached to the approved 10DLC campaign.
# - approval_phones.code_message_id: correlates Telnyx message.finalized failures back
#   to a pending confirmation code.
# - dispatches.provider_id index: fast lookup for Telnyx message.finalized DLR events.
class AddTelnyxRegistrationAndDeliveryTracking < ActiveRecord::Migration[8.2]
  def change
    add_column :telnyx_numbers, :registered_at, :datetime
    add_column :approval_phones, :code_message_id, :string
    add_index :approval_phones, :code_message_id
    add_index :dispatches, :provider_id
  end
end
