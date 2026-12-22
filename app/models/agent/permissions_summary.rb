# Summarises which tools ask an agent's person for approval, and why a saved
# Permission may currently be paused. Extracted from agents/permissions/index
# so the view renders facts instead of computing toolset set-algebra.
class Agent::PermissionsSummary
  attr_reader :agent, :asks_for_instructions, :every_send, :every_write,
              :never, :every_time, :regardless, :reaching, :scoped_line,
              :guests_line, :outside_line, :policy, :whose, :everything_regardless,
              :own_calendars_line, :unseen_guests_line, :works_for_line

  # The approved words: what asks whatever policy is picked (Tool::ChangeOwnMail,
  # Tool::SendText#stranger?, Tool::ChangeSettings).
  WHATEVER = "Whatever you pick here, it asks before deleting email and before texting a number that isn’t a contact or teammate " \
    "and hasn’t texted it first. Only you can approve a change to its settings. If you approve everything, free changes go ahead without asking."

  def initialize(agent)
    @agent = agent
    @asks_for_instructions = agent.asks_own_instruction_change?
    @every_send = Tool::AsksEverySend::TOOL_SETTINGS.keys.select { agent.asks_every_send?(it) }
    required = @every_send + (@asks_for_instructions ? [ "change_yourself" ] : [])

    declared, lookup = agent.toolset(agent.conversation&.connectors || [])
    offered = (agent.own_tools + declared + lookup + Tool::Catalog::ALWAYS + Tool::Catalog::SAVED_SIGN_INS).uniq
    asking = offered.reject { agent.tool_off?(it.tool_name) || (it.tool_name == "change_yourself" && !@asks_for_instructions) || it == Tool::SignInWithSavedPassword }
                    .select { it.respond_to?(:always?) && (it.asks == :approval || @every_send.include?(it.tool_name)) }

    @every_write = asking.flat_map { it.try(:members) || [ it ] }.select { it.try(:asks_every_write?) }.index_by(&:tool_name)
    scoped_tools = asking.select { it.try(:always_with_recipients?) && !it.always? && !@every_send.include?(it.tool_name) }
    scoped = labels(scoped_tools)
    @scoped_line = "To #{or_sentence(scoped)} only an “Always” for every recipient of it, or for its chat, lets it go without asking; another recipient beside them asks." if scoped.any?

    @never = labels((asking - scoped_tools).select { !it.always? || required.include?(it.tool_name) })
    @every_time = labels(asking.select(&:every_time?).reject { it.even_approving_everything? || required.include?(it.tool_name) })
    @regardless = labels(asking.select { it.even_approving_everything? || required.include?(it.tool_name) })
    # Under Approve everything a calendar save or delete runs unasked unless it mails a guest outside the workspace
    # (Tool::Inviting#mails_outside?), its guests can't be read, or the delete is off the agent's own calendars
    # (Tool::CalendarDelete#even_approving_everything?): said apart, in the approved words.
    @everything_regardless = labels(asking.select { (it.even_approving_everything? && it != Tool::CalendarDelete) || required.include?(it.tool_name) })
    if asking.include?(Tool::CalendarDelete)
      @own_calendars_line = "It saves events, and deletes them on its own calendars, without asking. It asks first when an email would go to a " \
        "guest outside your team, unless you said Always for every outside guest on it. Cancelling an event with outside guests " \
        "always asks, and so does deleting on a calendar that isn’t its own."
      @unseen_guests_line = "If it can’t see who’s invited to an event, it asks before touching it, even if you said Always."
    end
    # An assistant working for someone else keeps its owner's card for her saved sign-ins and keys (Tool::VaultUse).
    @works_for_line = "This assistant works for #{agent.assignee}. It always asks you before using your saved sign-ins or keys, " \
      "or asking someone outside your team for a sign-in, even if you approve everything. The rest follows the settings on this page." if agent.assignee
    @reaching = labels(asking.select { it.try(:reaches_others?) }.reject { it.even_approving_everything? || required.include?(it.tool_name) })

    reaching_tools = offered.reject { agent.tool_off?(it.tool_name) }
    with_guests = labels(reaching_tools.select { it.try(:asks_with_guests?) })
    @guests_line = "To #{or_sentence(with_guests)} with guests other than you, or emailing guests, it asks every time too." if with_guests.any?
    outside = labels(reaching_tools.select { it.try(:asks_outside?) })
    @outside_line = "To #{or_sentence(outside)} with anyone outside your own domain, or anyone with the link, it asks every time too." if outside.any?

    @policy = agent.approvals
    @whose = agent.workspace.approval_policy && @policy.name == agent.workspace.approval_policy ? "Its workspace" : "This install"
  end

  def paused_note(permission)
    if permission.tool_name == "change_yourself"
      " · not used: own-instruction approval is set separately"
    elsif permission.never_honoured?
      " · not used: it is only ever “Always” for a recipient"
    elsif every_send.include?(permission.tool_name)
      " · not used: #{agent} is set to #{Tool::AsksEverySend::TOOL_SETTINGS.fetch(permission.tool_name).last.downcase_first}"
    elsif (paused = every_write[permission.tool_name])
      " · not used: #{paused.server} asks before every write"
    end
  end

  private
    def labels(tools) = tools.map { it.label.downcase_first }
    def or_sentence(list) = list.to_sentence(two_words_connector: " or ", last_word_connector: ", or ")
end
