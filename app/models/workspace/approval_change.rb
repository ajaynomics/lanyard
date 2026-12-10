# A person changed one of the two approval settings shown in agent Permissions.
# Store values as saved, not the request or the effective policy it inherited.
class Workspace::ApprovalChange < ApplicationRecord
  LABELS = {
    "asks_every_email" => "Ask before every email",
    "approval_policy" => "Workspace approval policy"
  }.freeze
  VALUES = {
    "asks_every_email" => { "false" => "Off", "true" => "On" }.freeze,
    "approval_policy" => Workspace::ApprovalPolicy::CHOICES.merge(nil => "Install's default").freeze
  }.freeze
  RECENT_LIMIT = 10

  encrypts_content :alias_email

  belongs_to :workspace
  belongs_to :agent, optional: true
  belongs_to :changed_by, class_name: "User", optional: true

  validates :changed_by_id, presence: true, on: :create
  validates :field, inclusion: { in: LABELS.keys }
  validate :setting_change

  scope :recent_for, ->(agent) do
    where(agent_id: [ nil, agent.id ]).order(created_at: :desc, id: :desc).limit(RECENT_LIMIT).includes(:changed_by)
  end

  def self.save_agent_settings(agent, attributes, by:, email:)
    save_change(agent.workspace, agent, "asks_every_email", attributes, by:, email:)
  end

  def self.save_workspace_policy(workspace, attributes, by:, email:)
    save_change(workspace, nil, "approval_policy", attributes, by:, email:)
  end

  def label = LABELS.fetch(field)
  def actor_label = alias_email || changed_by&.to_s.presence || "Deleted person"
  def value_labels = VALUES.fetch(field).values_at(old_value, new_value)

  class << self
    private
      def save_change(workspace, agent, field, attributes, by:, email:)
        record = agent || workspace
        record.with_lock(requires_new: true) do
          # A concurrent move must not turn access in the old workspace into a write in the new one.
          raise ActiveRecord::RecordNotFound if agent && agent.workspace_id != workspace.id
          raise ActiveRecord::Rollback unless record.update(attributes)

          if (values = record.saved_change_to_attribute(field))
            # An install may sign several verified people into one owner account.
            alias_email = email unless email.to_s.casecmp?(by.email.to_s)
            workspace.approval_changes.create!(agent:, changed_by: by, alias_email:, field:,
              old_value: values.first&.to_s, new_value: values.last&.to_s)
          end
          true
        end || false
      end
  end

  private
    def setting_change
      return unless (values = VALUES[field])

      target_matches = field == "asks_every_email" ? agent && agent.workspace_id == workspace_id : agent_id.nil?
      errors.add(:agent, :invalid) unless target_matches
      errors.add(:old_value, :invalid) unless values.key?(old_value)
      errors.add(:new_value, :invalid) unless values.key?(new_value) && old_value != new_value
    end
end
