# A tool that uses its agent's vault items: while
# the agent is assigned, they may be its workspace owner's own, so only the
# owner allows a call and no Always grant applies or is offered; otherwise
# any member, as before (Tool#approver). Approve everything doesn't skip that
# card either: that policy covers the workspace's own saved sign-ins,
# not an assignee using the owner's.
module Tool::VaultUse
  def approver = (agent.workspace.owner if agent.assignee)
  def always_with_recipients? = !agent.assignee && super
  def even_approving_everything? = agent.assignee.present? || super
end
