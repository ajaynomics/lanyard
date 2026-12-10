# Why a run stopped, in words a person can act on. The thread says it after
# "Stopped" (her own words, SAID_BY_HER, without it); a notification says it
# whole, and only for a kind it knows.
module Conversation::Failure
  COMPUTER_HOLD_EXPIRED = "computer_hold_expired".freeze
  COMPUTER_HELD_TEXT = "this computer is being rebuilt; try again shortly.".freeze
  MONTHLY_LIMIT = "monthly_limit".freeze
  # No plan of her own to think on (Agent#can_think?). Its words are in
  # config/locales/en.yml (own_plan).
  PLAN_NEEDED = "plan_needed".freeze
  MONTHLY_LIMIT_REFUSAL = "Not delivered: this agent's workspace has reached its monthly spending limit. Send it again from the 1st of next month (UTC).".freeze
  # The install's cap on awake computers is reached: the platform refuses to
  # wake hers (agent/computers.mjs). The approved words (2328e350), %{app} the
  # install's name: the text is one GSM-7 SMS; the thread says the email's.
  COMPUTERS_BUSY = "computers_busy".freeze
  COMPUTERS_FULL = {
    text: "I can't use my computer right now. %{app} has been told.",
    email: "I can’t use my computer right now, and the %{app} team has been told."
  }.freeze

  TEXTS = {
    "compaction_failed" => "couldn’t summarize earlier messages. Type /compact to try again.",
    "compaction_refused" => "the model’s provider refused to summarize earlier messages (safety filter). Switching model may help, or type /compact to try again.",
    "rate_limited" => "the model’s usage limit is reached. Try again later, or switch subscription in settings.",
    COMPUTERS_BUSY => COMPUTERS_FULL[:email],
    "computer_held" => COMPUTER_HELD_TEXT,
    "computer_unavailable" => "this agent’s computer couldn’t be started. Try again shortly, or turn the computer off in the agent’s settings.",
    COMPUTER_HOLD_EXPIRED => COMPUTER_HELD_TEXT,
    MONTHLY_LIMIT => "this workspace has reached its monthly spending limit. Its agents can work again from the 1st of next month (UTC).",
    PLAN_NEEDED => nil, # I18n own_plan.thread, read when said (#text)
    "stalled" => "the agent stopped making progress, so its turn was ended. Send your message again.",
    "request_limit" => "this turn hit the safety stop on model requests, in case it was stuck in a loop. Send a message to carry on.",
    "request_timeout" => "the model sent nothing for five minutes, so the request was given up. Send a message to try again.",
    "gateway_not_allowed" => "this workspace can’t use the AI gateway’s models. Choose another model in the agent’s settings.",
    "gateway_only" => "this workspace uses only the AI gateway’s models. Choose one of them in the agent’s settings.",
    "own_credential_unusable" => "this workspace’s own sign-in or key can’t run this model. Choose another model, or change the key on the workspace’s Models page.",
    "credential_missing" => "this model isn’t signed in, or its sign-in can’t be opened. Sign in again on the Subscriptions page, or save an API key there."
  }.freeze

  # Why the sidecar refused a send for good, by its category: said when a
  # person's send fails, and when a held one is set aside (Conversation::Holding).
  REFUSALS = {
    "computer_unavailable" => "This agent’s computer is not available here. Turn it off in its settings, or ask for it to be set up.",
    "model_unavailable" => "This agent’s model is not available here. Choose another in its settings.",
    "tool_limit" => "This agent has more tools than it can be given. In its Tools settings, make a connector looked up rather than core, or switch some tools off."
  }.freeze
  # A self-serve person has no computer settings and one help line, the install's support address.
  SELF_SERVE_REFUSALS = {
    "computer_unavailable" => -> { "This agent’s computer is not available here. Write to #{DurableAssistants.config(:app, :support_address)} and we’ll sort it out." }
  }.freeze

  # Why the newest summary failed, under the thread, by the kind the sidecar
  # reports (Sidecar::FramesController::COMPACTION_FAILURES).
  COMPACTION_TEXTS = {
    "refused" => "Couldn’t summarize earlier messages: the model’s provider refused (safety filter). Switching model may help, or type /compact to try again.",
    "rate_limited" => "Couldn’t summarize earlier messages: the model’s usage limit is reached. Type /compact to try again later."
  }.freeze

  # Her own words, shown as she says them, not after "Stopped".
  SAID_BY_HER = [ PLAN_NEEDED, COMPUTERS_BUSY ].freeze

  # The approved words for a self-serve assistant whose computer couldn't be made or woken after every try (ComputerRetry):
  # the whole message, with nothing in front.
  def self.computer_stopped?(reason, conversation) = reason.to_s == "computer_unavailable" && conversation&.agent&.workspace&.self_serve? == true

  def self.computer_stopped(name)
    "#{name.presence || "Your assistant"}’s computer isn’t working, so she couldn’t finish this. " \
      "Write to #{DurableAssistants.config(:app, :support_address)} and we’ll look into it."
  end

  # Whether the words stand as they are, with no "Stopped" in front.
  def self.whole?(reason, conversation = nil) = SAID_BY_HER.include?(reason.to_s) || computer_stopped?(reason, conversation)

  def self.text(reason, conversation = nil)
    return computer_stopped(conversation.agent.name) if computer_stopped?(reason, conversation)
    return computers_full[:email] if reason.to_s == COMPUTERS_BUSY
    return I18n.t("own_plan.thread") if reason.to_s == PLAN_NEEDED
    TEXTS.fetch(reason.to_s) { reason.to_s.tr("_", " ") }
  end

  # Her answer by text or email when she has no plan (Conversation#stop_for_no_plan):
  # the text names the Models page in words, as a text carries no link; the email links it.
  def self.plan_needed(agent)
    page = URI.join(DurableAssistants.config(:app, :url).to_s,
      Rails.application.routes.url_helpers.workspace_credentials_path(agent.workspace)).to_s
    owner = agent.workspace.owner
    first = owner&.named? ? owner.name.split.first : owner.to_s
    { text: I18n.t("own_plan.text"), subject: I18n.t("own_plan.subject"),
      email: I18n.t("own_plan.email", first: first, link: page, name: agent.name) }
  end

  # Why a send was refused, in the words of the workspace it was sent in, or nil for a category with none.
  def self.refusal(category, workspace)
    (SELF_SERVE_REFUSALS[category]&.call if workspace&.self_serve?) || REFUSALS[category]
  end

  def self.computers_full = COMPUTERS_FULL.transform_values { format(it, app: DurableAssistants.config(:app, :name)) }

  def self.compaction_text(reason) = COMPACTION_TEXTS.fetch(reason.to_s, "Couldn't summarize earlier messages. Type /compact to try again.")

  def self.sentence(reason, conversation = nil)
    return "Stopped before finishing. Open the conversation to see why." unless TEXTS.key?(reason.to_s)
    status(reason, conversation)
  end

  # The thread's status line: "Stopped: why", or her own words as they are.
  def self.status(reason, conversation = nil)
    whole?(reason, conversation) ? text(reason, conversation) : "Stopped: #{text(reason, conversation)}"
  end
end
