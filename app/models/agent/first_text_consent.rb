# First outbound SMS to a number that never texted the agent needs either
# (a) a prior inbound text, or (b) owner-confirmed verbal consent, in which
# case the first SMS is OPENER (Brand, whose assistant, HELP, STOP, freq/rates).
class Agent::FirstTextConsent
  # The first text to someone new, who may not know the customer: whose assistant texts
  # them. The customer by name, else their business, else the agent by its own name (#whose). Never "your",
  # which is the customer's own welcome (Agent::Welcome::OPT_IN), nor an email address (User#named?).
  OPENER = "%{app}: you'll get texts from %{whose} at %{site}. Msg frequency varies. " \
    "Msg & data rates may apply. Reply HELP for help, STOP to opt out.".freeze
  APPROVAL_ERROR = "Confirm that this person verbally agreed to texts before sending.".freeze
  REFUSAL = "Nothing was sent: %<to>s has never texted %<agent>s and verbal consent was not confirmed. " \
    "Ask them to text first, or confirm their verbal consent on the approval card.".freeze

  def self.needed?(invocation)
    invocation&.tool_name == Tool::SendText.tool_name &&
      needed_for?(invocation.agent, invocation.call_arguments["to"], invocation: invocation)
  end

  def self.needed_for?(agent, to, invocation: nil)
    normalized = Workspace::Contact.normalize(to)
    return false if normalized.blank? || agent.workspace.member_contact?(normalized) || agent.texted_by?(normalized) ||
      member_cell?(agent, normalized)

    earlier = agent.invocations.where(tool_name: Tool::SendText.tool_name)
      .where(id: Dispatch.where.not(state: "not_sent").select(:invocation_id)) # tenancy-ok: her own calls, that went
    earlier = earlier.where.not(id: invocation.id) if invocation&.id
    earlier.pluck(:arguments).none? { Workspace::Contact.normalize(it["to"]) == normalized }
  end

  # A cell any of her workspace's people confirmed, shared or not. Matched here, never by where(number:): that
  # lookup carries the plain number too (unencrypted data is still read), and the SQL log would keep it.
  def self.member_cell?(agent, number)
    ApprovalPhone.confirmed.where(user_id: agent.workspace.memberships.select(:user_id)).any? { it.number == number } # tenancy-ok: her workspace's own people
  end

  def self.confirmed?(invocation) = invocation&.approval&.verbal_consent_at.present?
  def self.confirmation_text(agent)
    format(OPENER, app: DurableAssistants.config(:app, :name), whose: whose(agent), site: URI(DurableAssistants.config(:app, :url).to_s).host)
  end

  # What a first text sends: the opener, then her words. Two texts while the opener is one SMS; past it the opener
  # goes as an MMS, which may reach the phone after an SMS sent behind it, so both go as one text (#together).
  def self.first_text(agent, body) = together(agent, body) || [ confirmation_text(agent), body ]

  # The one text a first text goes as when its opener is past one SMS: the opener, a blank line, her words, in
  # that order whatever the carrier does. Nil when the opener fits one SMS.
  def self.together(agent, body)
    opener = confirmation_text(agent)
    "#{opener}\n\n#{body}" unless DurableAssistants::Voipms.sms?(opener)
  end

  # Who works for whom, as Agent#email_signature has it: the workspace's owner, and its name or the business
  # named at sign-up. An agent always has a name (Agent validates it).
  def self.whose(agent)
    customer = agent.workspace.owner || agent.user
    business = agent.workspace.name.presence || agent.intake&.dig("business_name").presence
    if customer&.named? then "#{customer.name.squish}'s assistant"
    elsif business then "#{business.squish}'s assistant"
    else "#{agent.name.squish}, an assistant"
    end
  end
  def self.refusal_for(agent, to) = format(REFUSAL, to: Workspace::Contact.label(to), agent: agent.name)

  def self.check!(agent, to, because: nil, invocation: nil)
    return if because.in?(%i[ code reply ]) || (because.is_a?(Conversation::Submission) && because.answers_text_from?(to))
    return if (invocation && confirmed?(invocation)) || !needed_for?(agent, to, invocation: invocation)

    raise Agent::TextsNotAgreed, refusal_for(agent, to)
  end
end
