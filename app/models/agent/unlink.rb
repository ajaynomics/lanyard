# Make it mine: when the person an agent is assigned to takes it,
# the giver's own outside accounts stop reaching it, wherever they are kept,
# and none of her originals is touched. Her
# connections on its thread and branches and the model plans saved on it go
# back to her own workspace, and so do her workspace-wide ones and its
# workspace's plans (only its owner saves those) while it is the workspace's
# only agent, as an assigned one is (Agent::Assignable); beside others they
# serve them too, and stay. Its links to the mailboxes, calendars and Telegram
# bot she set up for it go, while the accounts stay hers. Her approval phone,
# if this agent texts it, moves to a texting agent in a workspace she owns, or
# goes until there is one, never left without an agent. Its
# Gmail inbox and her saved sign-ins go with her ownership
# (Workspace::Membership#take_ownership).
class Agent::Unlink
  def initialize(agent, from:)
    @agent, @giver = agent, from
  end

  # What stops reaching it, in words, for both of them to read.
  def names
    connectors.map { "its #{it.name} connection" } + plans.map { "the model plan #{it.name}" } +
      agent.mail_accounts.map { "its #{it.address} mailbox" } + agent.calendar_servers.map { "its calendar at #{URI(it.url).host}" } +
      [ ("its Telegram bot" if agent.telegram_bot) ].compact
  end

  def unlink!
    ActiveRecord::Base.transaction do
      agent.gmail_inbox&.then { it.destroy! if it.mcp_server.user_id == giver.id }
      connectors.each { give_back_connector(it) }
      plans.each { give_back_plan(it) }
      [ agent.mail_accounts, agent.calendar_servers ].each(&:destroy_all)
      agent.telegram_bot&.destroy!
      give_back_phone
    end
  end

  private
    attr_reader :agent, :giver

    def home = giver.personal_workspace

    def alone? = agent.workspace.agents.where.not(id: agent).none?

    # On its thread and branches, and workspace-wide (no conversation) while it is alone there.
    def connectors
      threads = agent.conversations.ids + (alone? ? [ nil ] : [])
      agent.workspace.mcp_servers.where(user: giver, conversation_id: threads).to_a
    end

    def plans = agent.credentials.to_a + (alone? ? agent.workspace.credentials.to_a : [])

    def give_back_connector(connector)
      agent.core_connectors.where(mcp_server: connector).delete_all
      connector.gmail_reply_grants.where(agent:).delete_all
      connector.update!(workspace: home, conversation: nil)
    end

    def give_back_phone
      phone = giver.approval_phone
      return unless phone&.agent == agent

      if (texting = giver.texting_agent(giver.owned_workspaces.where.not(id: agent.workspace))) then phone.update!(agent: texting)
      else phone.destroy!
      end
    end

    # A third plan already named "<name> (from <agent>)" raises, and the take with it.
    def give_back_plan(plan)
      name = home.credentials.exists?(kind: plan.kind, name: plan.name) ? "#{plan.name} (from #{agent.name})" : plan.name
      plan.update!(owner: home, name:)
    end
end
