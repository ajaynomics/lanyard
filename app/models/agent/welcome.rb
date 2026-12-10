# A new person's first agent says hi: an email to the address they signed in
# with, where the install sends mail, as they sign up (SignUp), whatever their
# phone; and a text, in one part, as soon as it can text them: its own number
# on, and their mobile confirmed (ApprovalPhone), whichever comes last. Each
# once. Only their own agent does: one in a workspace someone else made it in
# isn't "your new assistant". The hello is two texts, a few seconds apart; the
# second offers to start with what they picked first as they signed up (SignUp#intake).
# The texts answer her own action, typing back the code, so they go at once.
class Agent::Welcome
  HELLO = "Hi, I'm %{name}, your new assistant. Save this number."
  # For a name over 15 characters.
  SHORT = "Hi, I'm %{name}. Save this number."
  PICKED = "You said %{pick} first. Want me to start there?"
  UNPICKED = "What should I take off your plate first?"
  APART = 5.seconds

  attr_reader :user, :agent

  def initialize(user, agent)
    @user, @agent = user, agent
  end

  def deliver
    return unless due? && claimed?

    deliver_first
    email
  end

  # The hello's first text; also run by a WelcomeJob queued `held:` before the hello stopped waiting.
  def deliver_first
    return unless due?
    send_text(texts.first)
    WelcomeJob.set(wait: APART).perform_later(user, agent, second: true)
  end

  # The hello's second text (WelcomeJob), after the first.
  def deliver_second
    send_text(texts.last) if user.welcomed_at && agent.texts? && user.approval_phone&.confirmed?
  end

  # The email, once per person; true when this sent it.
  def email
    return false unless agent.user_id == user.id && ApplicationMailer.delivers? && user.email.present?
    return false unless user.with_lock { user.welcome_emailed_at.nil? && user.update!(welcome_emailed_at: Time.current) }

    WelcomeMailer.welcome(user, agent).deliver_later
    true
  end

  # Each one SMS, plain GSM-7, whatever the name: past 15 characters it drops "your new assistant", then is cut.
  def texts
    limit = DurableAssistants::Voipms::SMS_LIMIT
    hello = agent.name.length <= 15 ? format(HELLO, name: agent.name) : format(SHORT, name: agent.name.truncate(limit - format(SHORT, name: "").length, omission: "").strip)
    pick = Array(agent.intake&.dig("take_first")).first
    [ hello, pick ? format(PICKED, pick: pick.downcase_first) : UNPICKED ]
  end

  def first_name = user.named? ? user.name.split.first : user.to_s

  private
    def due?
      phone = user.approval_phone
      agent.user_id == user.id && phone&.confirmed? && agent.texts?
    end

    # Once per person, whichever of the two ways gets here first.
    def claimed? = user.with_lock { user.welcomed_at.nil? && user.update!(welcomed_at: Time.current) }

    def send_text(body)
      return if agent.texts_stopped?(user.approval_phone.number)
      agent.text(to: user.approval_phone.number, body: body)
    rescue DurableAssistants::Voipms::Error, DurableAssistants::Voipms::Unconfirmed => error
      Rails.error.report(error, handled: true)
    end
end
