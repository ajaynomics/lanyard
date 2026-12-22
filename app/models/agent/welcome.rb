# A new person's first agent says hi: an email to the address they signed in
# with, where the install sends mail, as they sign up (SignUp), whatever their
# phone; and a text, in one part, as soon as it can text them: its own number
# on, and their mobile confirmed (ApprovalPhone), whichever comes last. Each
# once. Only their own agent does: one in a workspace someone else made it in
# isn't "your new assistant". The text is one, OPT_IN (10DLC), only to a ticked cell
# (ApprovalPhone#textable?). It answers her typing back the code, so it goes at once.
class Agent::Welcome
  # Filled in as Agent::IncomingText's keyword answers are (.fill); one plain GSM-7 SMS.
  # 160 with the longest live app name and host together (Lanyard Shared, lanyard.io.test).
  OPT_IN = "%{app}: you'll get texts from your assistant at %{site}. Msg frequency varies. " \
    "Msg & data rates may apply. Reply HELP for help, STOP to opt out.".freeze

  attr_reader :user, :agent

  def initialize(user, agent)
    @user, @agent = user, agent
  end

  def deliver
    if due? && claimed?
      deliver_first
      email
    elsif agent.user_id == user.id && user.approval_phone&.confirmed? && agent.texts? && !user.welcomed_at
      email
    end
  end

  # Also run by a WelcomeJob queued `held:`.
  def deliver_first
    send_text(texts.sole) if due?
  end

  # The email, once per person; true when this sent it.
  def email
    return false unless agent.user_id == user.id && ApplicationMailer.delivers? && user.email.present?
    return false unless user.with_lock { user.welcome_emailed_at.nil? && user.update!(welcome_emailed_at: Time.current) }

    WelcomeMailer.welcome(user, agent).deliver_later
    true
  end

  # What it texts her (setups/show shows it).
  def texts = user.approval_phone&.textable? ? [ Agent::IncomingText.fill(OPT_IN) ] : []

  def first_name = user.named? ? user.name.split.first : user.to_s

  private
    def due?
      phone = user.approval_phone
      agent.user_id == user.id && phone&.textable? && agent.texts?
    end

    # Once per person, whichever of the two ways gets here first.
    def claimed? = user.with_lock { user.welcomed_at.nil? && user.update!(welcomed_at: Time.current) }

    def send_text(body)
      return if agent.texts_stopped?(user.approval_phone.number)
      agent.text(to: user.approval_phone.number, body: body)
    rescue DurableAssistants::Carrier::Error, DurableAssistants::Carrier::Unconfirmed, Agent::TextsNotAgreed => error
      Rails.error.report(error, handled: true)
    end
end
