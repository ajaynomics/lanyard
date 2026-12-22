# An install admin's opening of an agent's thread (Admin::AgentsController):
# who signed in, which agent, when and why. Kept, with the agent's name, when
# the agent or the person goes.
class Agent::AdminView < ApplicationRecord
  belongs_to :agent, optional: true
  belongs_to :user, optional: true

  # How long an opening shows the thread to its admin, and refreshes it live
  # (Admin::Agents::ViewsController, Message#refresh_admin_views).
  OPEN_FOR = 1.hour

  scope :lasting, -> { where(created_at: OPEN_FOR.ago..) }

  validates :email, :reason, presence: true

  before_validation { self.agent_name ||= agent&.name }
end
