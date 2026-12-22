# What an agent on the basic plan (Agent#basic_plan?) says of it: that its
# settings are fixed, to a /model or /thinking or an ask to change them
# (FIXED); and once a day, under its first answer to its owner by text or
# email, whenever it runs on the install's lent plan (NUDGE; on the web, the
# screen says it already). A text's quote marks are straight (GSM-7); the
# screen's and email's curly.
class Agent::BasicPlan
  FIXED = "I can’t change that while I’m on %{app}’s basic plan. Connect your own Claude plan and I can: %{link}"
  # The page it links offers a Claude plan and a gateway.
  NUDGE = "I’m running on %{app}’s plan. You can connect your own Claude plan or gateway any time: %{link}"
  # Which plan it runs on, asked by its owner (Agent#basic_plan_note, Agent#own_plan_note).
  LENT = "I’m running on %{app}’s plan. You can connect your own Claude plan or gateway any time: %{link}"
  OWN = "I’m running on your own %{credential}. To change it: %{link}"
  # Her own credential as an owner's words name it, one for every Credential kind (Agent::BasicPlanTest); never
  # Credential.named's, whose "Gateway" is the Models page's label, not words for a sentence.
  OWN_NAMES = { "claude_sub" => "Claude plan", "anthropic_key" => "API key", "chatgpt_sub" => "ChatGPT plan",
    "openai_key" => "API key", "gateway" => "gateway" }.freeze

  # Settings, then Models, where she connects her plan (Workspaces::CredentialsController).
  def self.link(workspace)
    URI.join(DurableAssistants.config(:app, :url).to_s,
      Rails.application.routes.url_helpers.workspace_credentials_path(workspace)).to_s
  end

  def self.fixed(workspace, curly: true) = words(FIXED, workspace, curly:)

  # The plan `agent` runs on, in its owner's words: hers when one of her credentials runs its model
  # (Agent#thinking_credential, a gateway by the runs its kind declares), else the install's, lent.
  def self.current(agent, curly: true)
    credential = agent.thinking_credential
    credential ? words(OWN, agent.workspace, curly:, credential: OWN_NAMES.fetch(credential.kind)) : words(LENT, agent.workspace, curly:)
  end

  # NUDGE, once a DAY per owner, for her first answer on the lent plan
  # (Agent#on_lent_plan?, Conversation::AnswerBack): claimed on her with one conditional write,
  # so of two answers at once only one carries it. Nil when it isn't hers to have.
  DAY = 24.hours

  def self.daily(agent, curly: true)
    owner = agent.workspace.owner
    return unless owner && agent.on_lent_plan?
    claimed = User.where(id: owner.id, plan_nudged_at: [ nil, ...DAY.ago ]).update_all(plan_nudged_at: Time.current) == 1 # tenancy-ok: her own row, by the id reached through the agent's workspace
    words(NUDGE, agent.workspace, curly:) if claimed
  end

  def self.words(text, workspace, curly: true, **more)
    said = format(text, app: DurableAssistants.config(:app, :name), link: link(workspace), **more)
    curly ? said : said.tr("’", "'")
  end
end
