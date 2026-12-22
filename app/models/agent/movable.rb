# An agent moves to another workspace (docs/design/workspaces.md, section 1):
# an explicit act, by the owner of the workspace it is in, to one she is in,
# and logged. The same on its Move page and through move_agent.
#
# What is its own goes with it: its thread and history, notes, documents,
# skills, routines, computer, address, number, mail accounts, calendars and
# bots, and its thread's own connectors. What was the old workspace's stays:
# its connectors, which the agent no longer carries; the outside contacts it
# routed to the agent; a member's choice of it as their only contact. Anyone
# not in the new workspace takes back their "Always", as a removed member
# does. A Concourse identity is judged against the new workspace's home
# network, a bridge waiting for its owner; one in the organization the
# install keeps for its workspace moves to the destination's first, if the
# install keeps that too (move_on_concourse). A Campfire bot stays on a Campfire
# both workspaces use, forgetting the old one's rooms, and otherwise is
# removed there and made anew on the new one's.
module Agent::Movable
  extend ActiveSupport::Concern

  def movable_by?(person) = owned_by?(person)

  # Where this person may move it: their other workspaces.
  def destinations_for(person) = person.workspaces.where.not(id: workspace_id).personal_first

  def move_to(destination, by:, assigning: false)
    source_id = workspace_id
    from = nil
    leaving_campfire = false
    confirming_campfire = campfire_bot.present? && destination.campfire_url != workspace.campfire_url && move_refusal(destination, by:, assigning:).nil?
    campfire_bot.confirm_if_possible if confirming_campfire
    if move_refusal(destination, by:, assigning:).nil? && (problem = move_on_concourse(destination))
      errors.add(:base, problem)
      return false
    end
    with_reporting_lock(destination.id) do
      errors.clear
      if workspace_id != source_id
        errors.add(:base, "This agent moved to another workspace. Open the Move page again.")
        return false
      end
      if (problem = move_refusal(destination, by:, assigning:))
        errors.add(:base, problem)
        return false
      end
      from = workspace
      leaving_campfire = campfire_bot.present? && destination.campfire_url != from.campfire_url
      if leaving_campfire
        # The removal runs after commit but belongs on the old server.
        campfire_bot.agent = from.agents.find(id)
        confirming_campfire ? campfire_bot.destroy_after_confirm! : campfire_bot.destroy!
      end
      core_connectors.delete_all
      connector_moves.delete_all
      saved_sign_in_grants.delete_all
      update!(workspace: destination, assignee: nil)
      conversations.each do |conversation|
        # The connector goes with the agent; the old workspace's permission does not.
        conversation.mcp_servers.each { it.gmail_reply_grants.delete_all if it.google == :gmail }
        conversation.mcp_servers.where.not(gmail_grant: nil).each do |connector|
          connector.clear_gmail_grant!(connector.gmail_grant.except("email", "granted_at").merge("revoked_at" => Time.current.iso8601))
        end
        conversation.mcp_servers.update_all(workspace_id: destination.id)
      end
      from.contact_routes.where(agent: self).delete_all
      from.memberships.where(sole_contact: self).update_all(sole_contact_id: nil)
      permissions.where.not(granted_by: destination.members).delete_all
      campfire_bot.update!(rooms: {}) if campfire_bot && !leaving_campfire
      concourse_agents.each { it.approve_again(by) }
      carry_office_connectors
    end
    CampfireBotJob.perform_later(self) if leaving_campfire && campfire.admin?
    Rails.logger.info "Agent #{id} moved from workspace #{from.id} to workspace #{destination.id} by user #{by.id}"
    true
  end

  # Why this person may not move it there, or nil.
  def move_refusal(destination, by:, assigning: false)
    if !movable_by?(by) then "Only #{workspace.owner}, who owns #{called(workspace)}, can move #{name}."
    elsif destination == workspace then "#{name} is in #{called(workspace)} already."
    elsif !destination.member?(by) then "#{by} isn't in #{called(destination)}, so #{name} can't go there."
    # It would carry in a computer, channels or connectors self-serve never allows (docs/permissions.md);
    # Assigning moves it from one self-serve workspace to another (Workspace.make(source:) copies self_serve,
    # so workspace.self_serve? is a defense-in-depth guard on the public assigning: kwarg).
    elsif destination.self_serve? && !(assigning && workspace.self_serve?) then "#{name} can't move into #{called(destination)}: it is self-serve."
    else mail_link
    end
  end

  private
    # Asked of Concourse first, outside the lock, as a join is: its refusal,
    # say for open tasks, refuses the whole move. Should the move here then
    # fail, the new identity is a bridge from where the agent is. Nil, or why not.
    def move_on_concourse(destination)
      identity = concourse_agents.find_by(organization: workspace.concourse_home)
      owner_sub = destination.owner.concourse_sub
      return unless identity && workspace.concourse_kept? && destination.concourse_kept? && owner_sub

      credential = DurableAssistants::Concourse::Install.move!(workspace_id: workspace_id, agent_id: id, to_workspace_id: destination.id, owner_sub:)
      identity.update!(**credential, cursor: nil, push_token: nil, checked_at: nil, check_error: nil)
      nil
    rescue DurableAssistants::Concourse::Client::Error => error
      Rails.error.report(error, handled: true, context: { agent_id: id })
      "Concourse didn't move #{name} (#{error.reason || error.message}), so it stays in #{called(workspace)}."
    end

    # Mail goes one step, within one workspace (Agent#mail_goes_one_step).
    def mail_link
      if (passing = mail_from_agents.first) then "#{passing} passes its mail to #{name}. Stop that first, then move it."
      elsif mail_to_agent then "#{name} passes its mail to #{mail_to_agent}. Stop that first, then move it."
      end
    end

    def called(workspace) = workspace.personal? ? "#{workspace.owner}'s workspace" : workspace.name
end
