# Additive, rollback-safe columns for voicemail privacy and bounded transcription retries:
# - agents.phone_number_assigned_at: records when an agent received its current number so
#   pre-assignment and prior-owner recordings on recycled numbers are never delivered or deleted.
# - voicemails.transcription_attempts: bounds the sweep's retries of failed transcriptions.
class AddVoicemailPrivacyAndRetryColumns < ActiveRecord::Migration[8.2]
  def change
    add_column :agents, :phone_number_assigned_at, :datetime
    add_column :voicemails, :transcription_attempts, :integer, default: 0, null: false
  end
end
