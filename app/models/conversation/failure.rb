# Why a run stopped, in words a person can act on. The thread says it after
# "Stopped" (her own words, SAID_BY_HER, without it); a notification says it
# whole, and only for a kind it knows.
module Conversation::Failure
  COMPUTER_HOLD_EXPIRED = "computer_hold_expired".freeze
  COMPUTER_HELD_TEXT = "this computer is being rebuilt; try again shortly.".freeze
  MONTHLY_LIMIT = "monthly_limit".freeze
  # No plan of her own to think on, as a send stopped before the install's
  # plan was lent by default (Conversation#deliver_held_for_plan). Its words
  # are in config/locales/en.yml (own_plan).
  PLAN_NEEDED = "plan_needed".freeze
  # A taken agent with no plan of its new owner's (Agent#can_think?): her own words, with where to add one.
  TAKEN_PLAN_NEEDED = "taken_plan_needed".freeze
  # The provider turned down the plan or key of her own she runs on (agent/runtime.mjs): her owner fixes it.
  OWN_CREDENTIAL_REJECTED = "own_credential_rejected".freeze
  # What a Concourse peer is told while the monthly ceiling holds: never money.
  MONTHLY_LIMIT_REFUSAL = "Not delivered: this assistant is paused until the 1st of next month (UTC). Send it again then.".freeze
  # The install's cap on awake computers is reached: the platform refuses to
  # wake hers (agent/computers.mjs). The approved words, %{app} the
  # install's name: the text is one GSM-7 SMS; the thread says the email's.
  COMPUTERS_BUSY = "computers_busy".freeze
  COMPUTERS_FULL = {
    text: "I can't use my computer right now. %{app} has been told.",
    email: "I can’t use my computer right now, and the %{app} team has been told."
  }.freeze

  # A run ended partway, by a person's Stop or by Rails (Conversation#end_stalled). The sidecar calls it cancelled, no
  # failure, once it is over, but its answer never came: the thread goes on saying so (Conversation#cut_short?).
  ABORTED = "aborted".freeze
  STALLED = "stalled".freeze
  CUT_SHORT = [ ABORTED, STALLED ].freeze

  TEXTS = {
    ABORTED => "this answer was cut short. Send a message to carry on.",
    "compaction_failed" => "couldn’t summarize earlier messages. Type /compact to try again.",
    "compaction_refused" => "the model’s provider refused to summarize earlier messages (safety filter). Switching model may help, or type /compact to try again.",
    "rate_limited" => "the model’s usage limit is reached. Try again later, or switch subscription in settings.",
    COMPUTERS_BUSY => COMPUTERS_FULL[:email],
    "computer_held" => COMPUTER_HELD_TEXT,
    "computer_unavailable" => "this agent’s computer couldn’t be started. Try again shortly, or turn the computer off in the agent’s settings.",
    COMPUTER_HOLD_EXPIRED => COMPUTER_HELD_TEXT,
    MONTHLY_LIMIT => nil, # Its own words, with the support address (#monthly_limit)
    PLAN_NEEDED => nil, # I18n own_plan.thread, read when said (#text)
    TAKEN_PLAN_NEEDED => nil, # config/locales/en.yml (failure), with its workspace's link (#line)
    STALLED => "the agent stopped making progress, so its turn was ended. Send your message again.",
    "request_limit" => "this turn hit the safety stop on model requests, in case it was stuck in a loop. Send a message to carry on.",
    "request_timeout" => "the model sent nothing for five minutes, so the request was given up. Send a message to try again.",
    "gateway_not_allowed" => "this workspace can’t use the AI gateway’s models. Choose another model in the agent’s settings.",
    "gateway_only" => "this workspace uses only the AI gateway’s models. Choose one of them in the agent’s settings.",
    "own_credential_unusable" => "this workspace’s own sign-in or key can’t run this model. Choose another model, or change the key on the workspace’s Models page.",
    "credential_missing" => nil, # config/locales/en.yml (failure), read when said (#line)
    OWN_CREDENTIAL_REJECTED => nil # config/locales/en.yml (failure), with the Models page of the one in use (#line)
  }.freeze
  # The kinds whose words are in config/locales/en.yml (failure), by reader (#line).
  LINES = [ "credential_missing", TAKEN_PLAN_NEEDED, OWN_CREDENTIAL_REJECTED ].freeze

  # Why the sidecar refused a send for good, by its category: said when a
  # person's send fails, and when a held one is set aside (Conversation::Holding).
  REFUSALS = {
    "computer_unavailable" => "This agent’s computer is not available here. Turn it off in its settings, or ask for it to be set up.",
    "model_unavailable" => "This agent’s model is not available here. Choose another in its settings.",
    "tool_limit" => "This agent has more tools than it can be given. In its Tools settings, make a connector looked up rather than core, or switch some tools off."
  }.freeze
  # A self-serve person has no computer settings and one help line, the install's support address. The approved words
  # by her assistant's name, and the support address only where the install has one.
  SELF_SERVE_REFUSALS = {
    "computer_unavailable" => {
      support: "%{name}’s computer isn’t available. Write to %{support} for help.",
      no_support: "%{name}’s computer isn’t available."
    }
  }.freeze

  # Why the newest summary failed, under the thread, by the kind the sidecar
  # reports (Sidecar::FramesController::COMPACTION_FAILURES).
  COMPACTION_TEXTS = {
    "refused" => "Couldn’t summarize earlier messages: the model’s provider refused (safety filter). Switching model may help, or type /compact to try again.",
    "rate_limited" => "Couldn’t summarize earlier messages: the model’s usage limit is reached. Type /compact to try again later."
  }.freeze

  # The self-serve lines (`Workspace#self_serve?`), her name first.
  SELF_SERVE = {
    unsent: "%{name} didn’t get this message. Send it again in a few minutes. If it still fails, write to %{support}.",
    saved: "%{name} isn’t answering right now. Here’s everything saved so far.",
    held: "%{name} isn’t answering right now. Trying again in a minute.",
    snag: "%{name} hit a snag. Trying again in a minute."
  }.freeze

  # The standard install's fallbacks.
  STANDARD = {
    unsent: "The agent couldn’t be reached. Send your message again in a few minutes.",
    saved: "The agent couldn’t be reached. Here’s everything saved so far.",
    held: "The agent couldn’t be reached, so some messages haven’t gone out yet. Trying again in a minute.",
    snag: "Something went wrong, so some messages haven’t gone out yet. Trying again in a minute."
  }.freeze

  # Her own words, shown as she says them, not after "Stopped".
  SAID_BY_HER = [ PLAN_NEEDED, TAKEN_PLAN_NEEDED, COMPUTERS_BUSY ].freeze

  # Only a self-serve workspace has the ceiling (Workspace#over_monthly_ceiling?). The approved words, whole: free, nothing charged, back on the 1st, and no amount.
  def self.monthly_limit
    "Your assistant has used this month’s free early access and is paused until the 1st. Nothing is charged. " \
      "Questions? #{DurableAssistants.config(:app, :support_address)}"
  end

  # The approved words for a self-serve assistant whose computer couldn't be made or woken after every try (ComputerRetry):
  # the whole message, with nothing in front.
  def self.computer_stopped?(reason, conversation) = reason.to_s == "computer_unavailable" && conversation&.agent&.workspace&.self_serve? == true

  def self.computer_stopped(name)
    "#{name.presence || "Your assistant"}’s computer isn’t working, so she couldn’t finish this. " \
      "Write to #{DurableAssistants.config(:app, :support_address)} and we’ll look into it."
  end

  # Whether the words stand as they are, with no "Stopped" in front.
  def self.whole?(reason, conversation = nil) = [ *SAID_BY_HER, MONTHLY_LIMIT ].include?(reason.to_s) || computer_stopped?(reason, conversation)

  def self.text(reason, conversation = nil, recipient: nil)
    return computer_stopped(conversation.agent.name) if computer_stopped?(reason, conversation)
    return computers_full[:email] if reason.to_s == COMPUTERS_BUSY
    return I18n.t("own_plan.thread") if reason.to_s == PLAN_NEEDED
    return monthly_limit if reason.to_s == MONTHLY_LIMIT
    return line(reason, conversation, recipient:) if LINES.include?(reason.to_s)
    TEXTS.fetch(reason.to_s) { reason.to_s.tr("_", " ") }
  end

  # A kind's words for one reader: a notification's recipient reads the owner's or a member's where the kind has
  # them, and the thread's status, which everyone sees, reads everyone's (`status`). Words that name the install's
  # support address read their `_no_support` ones where it has none (Conversation::AnswerBack.support_address).
  # Words by the plan her model runs on read `claude`'s for a model a Claude plan runs (Credential.kinds_for),
  # else `other`'s. %{link}: the Models page of the plan or key she runs on (#models_link).
  def self.line(reason, conversation, recipient: nil)
    lines = I18n.t("failure.#{reason}")
    lines = lines.fetch(Credential.kinds_for(conversation.agent.running_model).include?("claude_sub") ? :claude : :other) if lines.key?(:other)
    reader = recipient && (conversation.agent.workspace.owned_by?(recipient) ? :owner : :member)
    reader = :status unless lines.key?(reader)
    support = Conversation::AnswerBack.support_address
    reader = :"#{reader}_no_support" if support.nil? && lines.key?(:"#{reader}_no_support")
    I18n.interpolate(lines.fetch(reader), support:, link: (models_link(conversation.agent) if conversation))
  end

  # Her own Models page when the plan or key she runs on is hers (Agent#thinking_credential_for), else her
  # workspace's: a self-serve agent has no page of its own (Agents::CredentialsController), nor a person's key one.
  def self.models_link(agent)
    routes = Rails.application.routes.url_helpers
    own = agent.thinking_credential_for(agent.running_model)&.owner == agent && !agent.workspace.self_serve?
    URI.join(DurableAssistants.config(:app, :url).to_s,
      own ? routes.agent_section_path(agent, :credentials, only_path: true) : routes.workspace_credentials_path(agent.workspace)).to_s
  end

  # The self-serve line for `agent` on a self-serve install, else the install's own words.
  def self.said(words, agent, otherwise = STANDARD.fetch(words))
    return otherwise unless agent.workspace.self_serve?

    format(SELF_SERVE.fetch(words), name: agent.name.presence || "Your assistant",
      support: DurableAssistants.config(:app, :support_address))
  end

  # Why a send was refused, in the words of the workspace it was sent in, or nil for a category with none. A self-serve
  # line names `agent` as she gave it, else "Your assistant", or "your assistant" where the words don't start a
  # sentence (`starts: false`, after a colon).
  def self.refusal(category, workspace, agent: nil, starts: true)
    return REFUSALS[category] unless workspace&.self_serve? && (lines = SELF_SERVE_REFUSALS[category])

    support = Conversation::AnswerBack.support_address
    name = agent&.name.presence || (starts ? "Your assistant" : "your assistant")
    support ? format(lines.fetch(:support), name:, support:) : format(lines.fetch(:no_support), name:)
  end

  def self.computers_full = COMPUTERS_FULL.transform_values { format(it, app: DurableAssistants.config(:app, :name)) }

  def self.compaction_text(reason) = COMPACTION_TEXTS.fetch(reason.to_s, "Couldn't summarize earlier messages. Type /compact to try again.")

  # `recipient`: whom a notification tells, who may have words of their own (#line).
  def self.sentence(reason, conversation = nil, recipient: nil)
    return "Stopped before finishing. Open the conversation to see why." unless TEXTS.key?(reason.to_s)
    status(reason, conversation, recipient:)
  end

  # The thread's status line: "Stopped: why", or her own words as they are.
  def self.status(reason, conversation = nil, recipient: nil)
    words = text(reason, conversation, recipient:)
    whole?(reason, conversation) ? words : "Stopped: #{words}"
  end
end
