# What an agent on the basic plan (Agent#basic_plan?) says of it: that its
# settings are fixed, to a /model or /thinking or an ask to change them
# (FIXED); and once a day, under its first answer to its owner by text or
# email (NUDGE; on the web, the screen says it already). A
# text's quote marks are straight (GSM-7); the screen's and email's curly.
class Agent::BasicPlan
  FIXED = "I can’t change that while I’m on %{app}’s basic plan. Connect your own Claude plan and I can: %{link}"
  NUDGE = "I’m on %{app}’s basic plan for now, so my settings are fixed. Connect your own Claude plan to change them: %{link}"

  # Settings, then Models, where she connects her plan (Workspaces::CredentialsController).
  def self.link(workspace)
    URI.join(DurableAssistants.config(:app, :url).to_s,
      Rails.application.routes.url_helpers.workspace_credentials_path(workspace)).to_s
  end

  def self.fixed(workspace, curly: true) = words(FIXED, workspace, curly:)

  # NUDGE, once a DAY per owner, for her first answer on the basic plan
  # (Conversation::AnswerBack): claimed on her with one conditional write,
  # so of two answers at once only one carries it. Nil when it isn't hers to have.
  DAY = 24.hours

  def self.daily(agent, curly: true)
    owner = agent.workspace.owner
    return unless owner && agent.basic_plan?
    claimed = User.where(id: owner.id, plan_nudged_at: [ nil, ...DAY.ago ]).update_all(plan_nudged_at: Time.current) == 1 # tenancy-ok: her own row, by the id reached through the agent's workspace
    words(NUDGE, agent.workspace, curly:) if claimed
  end

  def self.words(text, workspace, curly: true)
    said = format(text, app: DurableAssistants.config(:app, :name), link: link(workspace))
    curly ? said : said.tr("’", "'")
  end
end
