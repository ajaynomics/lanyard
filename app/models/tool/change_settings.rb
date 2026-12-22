# Changes the agent's own settings, and its owner's notifications, when asked:
# what Settings saves, through the same models and the same rules (Agent#plan_fixes?,
# Agent's validations). Each setting is named here; the schema takes no other,
# so its name, instructions, accounts and approvals are never this tool's.
#
# Every change waits on its owner's card, her own self-serve ask included
# (every_time), and never offers "Always": a mail or a page the agent read must
# not change it unseen. A model or a thinking level is paid for, so it asks
# even where everything is approved. Only the owner answers.
#
# Its answer says what each setting was, so asking again with that undoes it;
# the call's ledger row (Invocation) is the record of who changed what.
class Tool::ChangeSettings < Tool
  # The agent's own, as its settings name them.
  AGENT = { "title" => "Title", "time_zone" => "Time zone", "thinking_level" => "Thinking", "model" => "Model" }.freeze
  # Its owner's notifications, as Settings, Notifications names them (Settings::NotificationsController).
  PUSH = { "push_messages" => "Messages", "push_needs_you" => "Needs you", "push_errors" => "Errors" }.freeze
  # What costs money, as its card names it: a model, and a thinking level, which spends more on it.
  PAID = { "model" => "model", "thinking_level" => "thinking" }.freeze

  description "Change your own settings, or your owner's notifications, when she asks: give only what changes. " \
    "Your answer says what each was; to undo a change, call this again with that. " \
    "Your name, instructions, accounts and approvals are not settings here."
  argument :title, :string, required: false, max_length: Agent::TITLE_LIMIT, description: "Your title, shown under your name."
  argument :time_zone, :string, required: false, max_length: 100,
    description: "Your time zone as Rails names it, such as \"Eastern Time (US & Canada)\", or \"UTC\"."
  argument :thinking_level, :string, required: false, enum: Agent::THINKING_LEVELS, description: "How much you think before you answer."
  argument :model, :string, required: false, min_length: 1, max_length: 200,
    description: "The model you run on, by its name or route. It costs money, so your owner is asked every time."
  argument :push_messages, :boolean, required: false, description: "Whether your owner is notified of your messages."
  argument :push_needs_you, :boolean, required: false, description: "Whether your owner is notified when you need her answer."
  argument :push_errors, :boolean, required: false, description: "Whether your owner is notified when a reply fails."
  asks :approval, always: false
  changes_itself

  def every_time? = true
  def even_approving_everything? = paid?
  def approver = agent.workspace.owner

  def refusal
    return "Give at least one setting to change." if changes.empty?
    return Agent::BasicPlan.fixed(agent.workspace) if agent.plan_fixes?(changes.keys)
    model_refusal if changes.key?("model")
  end

  def approval_title(_arguments) = "Change #{agent.name}’s #{PAID.find { |key, _| changes.key?(key) }&.last || "settings"}?"
  def self_serve_title(arguments) = approval_title(arguments)

  # Each setting as it is now and as it would be, in words.
  def details(_arguments) = changes.to_h { |key, value| [ label(key), "#{words(key, current(key))} → #{words(key, value)}" ] }

  def call(**given)
    given = given.stringify_keys.slice(*AGENT.keys, *PUSH.keys)
    was = given.keys.index_with { current(it) }
    model = given.key?("model") ? { "model" => chosen_model.id } : {}
    agent.update!(given.slice(*AGENT.keys).merge(model))
    owner.update!(given.slice(*PUSH.keys)) if given.keys.intersect?(PUSH.keys)
    { was: was, now: given.keys.index_with { current(it) } }
  end

  private
    def changes = arguments.slice(*AGENT.keys, *PUSH.keys)
    def paid? = changes.keys.intersect?(PAID.keys)
    def owner = agent.workspace.owner

    def current(key) = AGENT.key?(key) ? agent.public_send(key) : owner.public_send(key)
    def label(key) = AGENT[key] || "#{PUSH.fetch(key)} notifications"

    def words(key, value)
      case key
      when "model" then model_name(value)
      when "thinking_level" then Agent::THINKING_LEVEL_NAMES.fetch(value.to_s, value.to_s)
      when *PUSH.keys then value ? "On" : "Off"
      else value.presence || "none"
      end
    end

    # A route by its name, or the words asked for by the model they match.
    def model_name(value)
      found = choices.find { it.id == value } || (matches.sole if value == changes["model"] && matches.one?)
      found&.name || value.to_s
    end

    def choices = @choices ||= ModelCatalog.choices(including: agent.model, workspace: agent.workspace, agent: agent)
    def matches = @matches ||= ModelCatalog.matching(changes["model"], workspace: agent.workspace, agent: agent)

    def chosen_model
      matches.one? ? matches.sole : raise(Refusal, model_refusal)
    end

    # As /model says it (AgentsController#choose_model), never repeating the words asked for.
    def model_refusal
      return if matches.one?
      offered = ModelCatalog.choices(workspace: agent.workspace, agent: agent).map(&:described)
        .to_sentence(two_words_connector: " or ", last_word_connector: ", or ")
      if matches.many?
        "That could be #{matches.map(&:described).to_sentence(two_words_connector: " or ", last_word_connector: ", or ")}. Give more of the one you want."
      else
        [ "No model matches that name.", ("You can choose #{offered}." if offered.present?) ].compact.join(" ")
      end
    end
end
