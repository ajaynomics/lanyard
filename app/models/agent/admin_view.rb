# An install admin's opening of an agent's thread (Admin::AgentsController):
# who signed in, which agent, when and why. Kept, with the agent's name, when
# the agent or the person goes.
class Agent::AdminView < ApplicationRecord
  belongs_to :agent, optional: true
  belongs_to :user, optional: true

  validates :email, :reason, presence: true

  before_validation { self.agent_name ||= agent&.name }
end
