# One assistant on the home page's directory (conversations/_card): who she
# is, how to reach her, what waits on the person and what she did this week.
class Agent::Card
  ROLE = "Office assistant"

  attr_reader :agent, :conversation, :waiting, :week

  delegate :name, :phone_label, :email_address, to: :agent

  def initialize(conversation, waiting:, week:)
    @conversation, @agent, @waiting, @week = conversation, conversation.agent, waiting, week
  end

  def role = agent.title || ROLE
end
