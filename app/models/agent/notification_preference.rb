# A person's exception to their notification defaults, not a setting of the agent.
class Agent::NotificationPreference < ApplicationRecord
  self.table_name = "agent_notification_preferences"

  CHOICES = { "default" => nil, "on" => true, "off" => false }.freeze

  belongs_to :membership, class_name: "Workspace::Membership"
  belongs_to :agent

  validates :enabled, inclusion: { in: [ true, false ] }
  validates :agent_id, uniqueness: { scope: :membership_id }
  validate :agent_in_membership_workspace

  private
    def agent_in_membership_workspace
      unless membership&.workspace&.agents&.exists?(id: agent_id)
        errors.add(:agent, "must be in the member’s workspace")
      end
    end
end
