# How an agent's end-of-turn words reach its owner: unset, as they always
# have; or "headless", where a turn with no one to answer (her own alarm or a
# routine) sends them to her by text or email
# (Conversation::AnswerBack.headless). The install sets one (APP__DELIVERY),
# and so may a workspace's owner, a workspace and an agent; the nearest set
# wins: the agent's, then its workspace's, then the owner's, then the install's.
# Unset everywhere is headed, the sign-up card's installs too.
class Delivery
  HEADLESS = "headless".freeze

  # An agent's, or a new one's in its workspace, the shape of ModelLimits.for.
  def self.for(workspace, agent = nil)
    new(install: DurableAssistants.config(:app, :delivery), owner: workspace&.owner&.delivery,
      workspace: workspace&.delivery, agent: agent&.delivery)
  end

  def initialize(install: nil, owner: nil, workspace: nil, agent: nil)
    @install, @owner, @workspace, @agent = install, owner, workspace, agent
  end

  # The setting in force: the nearest one set, nil when none is.
  def mode = [ @agent, @workspace, @owner, @install ].find(&:present?)

  def headless? = mode == HEADLESS

  # Whether a card waiting on her goes on as If I miss something (users.when_missed) says: only where no device of
  # hers gets it (Push.reaches?), or the agent is headless.
  def self.sends_on?(user, agent) = !Push.reaches?(user) || self.for(agent.workspace, agent).headless?
end
