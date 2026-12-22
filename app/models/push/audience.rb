# A notice from one agent to one of its workspace's members. The job keeps
# only these ids so a move or a new membership can't inherit an old notice.
class Push::Audience
  def self.for(user, agent)
    if agent.workspace.agents.exists?(id: agent.id) && (membership = user.memberships.find_by(workspace_id: agent.workspace_id))
      new(membership, agent)
    end
  end

  def self.find(memberships, scope)
    membership_id, user_id, workspace_id, agent_id = scope
    membership = memberships.find_by(id: membership_id, user_id: user_id, workspace_id: workspace_id)
    if (agent = membership&.workspace&.agents&.find_by(id: agent_id))
      new(membership, agent)
    end
  end

  attr_reader :agent, :user

  def initialize(membership, agent)
    @membership, @agent, @user = membership, agent, membership.user
  end

  def scope = [ @membership.id, @membership.user_id, @membership.workspace_id, agent.id ]

  def allows?(kind, fallback: false)
    account_choice = Push::CHOICES.fetch(kind)
    return false unless Admission.admits?(user.email)

    choice = @membership.notification_preferences.where(agent: agent).pick(:enabled)
    # The existing mail fallback doesn't consult the default push switches.
    choice.nil? ? (fallback || user.public_send(account_choice)) : choice
  end

  # A card waiting on this person by email, linking to it through the
  # sign-in: with no device to notify, any card; with one, an approval too
  # while they are headless, as a notice can go unseen.
  def mails?(invocation)
    allows?("needs_you", fallback: true) && agent.workspace.agents_mail? && @membership.hears_from?(agent) &&
      (!Push.reaches?(user) || (invocation.asks == :approval && headless_for?(invocation)))
  end

  private
    # With a device, an approval goes on only from a headless agent (Delivery), by If I miss
    # something (users.when_missed): Then email me, always; Then text me, when this card isn't texted to her
    # (ApprovalText.offered?: too big, or no textable cell), so it isn't lost; App only, never.
    def headless_for?(invocation)
      return false unless Delivery.for(agent.workspace, agent).headless?

      case user.when_missed
      when "email" then true
      when "text" then !ApprovalText.offered?(invocation, user)
      else false
      end
    end
end
