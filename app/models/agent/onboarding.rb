# Where an agent's owner is in setting it up, read from what is already kept:
# her cell confirmed (ApprovalPhone), her welcome sent (Agent::Welcome), and a
# Google account connected. No progress of its own is stored. The morning brief
# and the evening wrap are offers the agent makes, not steps: taken, each is a
# routine on her calendar like any other.
class Agent::Onboarding
  STEPS = %i[ phone welcomed google ].freeze

  def initialize(agent)
    @agent = agent
  end

  # Her two follow-ups while something is missing: by text to her confirmed cell, else by email. The approved words: a
  # text's quote marks straight (GSM-7), an email's curly. The second says it is the last, which the cap keeps true.
  NUDGES = [ "I'm ready to start work for you. I just need you to %{steps}: %{link}",
             "Still ready when you are. To get me going, %{steps}: %{link} I won't text about this again." ].freeze
  NUDGE_EMAILS = [ { subject: "Ready to start when you are", body: "I’m ready to start work for you. I just need you to %{steps}.\n\n%{link}" },
                   { subject: "Still ready to start", body: "I haven’t been able to start yet. When you have a moment, please %{steps}.\n\n%{link}\n\nThis is my last reminder." } ].freeze
  # What she does for each step. Her welcome is the app's to send, not hers to do, so it is never asked of her.
  ASKS = { phone: "confirm your phone", google: "connect your Google account" }.freeze

  # "a", "a and b", "a, b and c": no comma before "and".
  def self.joined(phrases) = phrases.to_sentence(words_connector: ", ", two_words_connector: " and ", last_word_connector: " and ")

  # A day after her welcome, then three days after; never a third (users.onboarding_nudged_at).
  FIRST = 24.hours
  SECOND = 72.hours
  # Only while it is day where her agent is.
  DAYTIME = 8...21

  # Texts her the follow-up due at `at`, if one is; true when it went. Claimed with one conditional
  # write before it goes, as Agent::BasicPlan.daily claims its line, so of two sweeps at once only one sends.
  def nudge!(at: Time.current)
    start = owner&.welcomed_at || owner&.welcome_emailed_at
    return false if start.nil? || asks.none?
    nudged = owner.onboarding_nudged_at
    which = if nudged.nil? then 0 elsif nudged < start + SECOND then 1 end
    return false unless which && at >= start + [ FIRST, SECOND ][which] && DAYTIME.cover?(at.in_time_zone(@agent.time_zone).hour)
    # Her channel: a confirmed cell that agreed to texts, else her email. A cell that texted STOP gets nothing, not mail instead.
    cell = owner.approval_phone&.then { it.number if it.textable? }
    return false if cell ? !@agent.texts? || @agent.texts_stopped?(cell) : owner.email.blank? || !ApplicationMailer.delivers?
    return false unless User.where(id: owner.id, onboarding_nudged_at: nudged).update_all(onboarding_nudged_at: at) == 1 # tenancy-ok: her own row, reached through her agent's workspace

    steps, link = self.class.joined(asks.values), link_for(asks.keys.first)
    if cell
      # Whole as one SMS while it fits, or one MMS on the same number (Voipms.send_text), so a link is never cut.
      @agent.text(to: cell, body: format(NUDGES[which], steps:, link:))
    else
      email = NUDGE_EMAILS[which]
      WorkspaceMailer.onboarding_nudge(@agent.workspace, subject: email[:subject], body: format(email[:body], steps:, link:)).deliver_later
    end
    true
  rescue DurableAssistants::Carrier::Error, DurableAssistants::Carrier::Unconfirmed => error
    Rails.error.report(error, handled: true)
    false
  end

  def missing = STEPS.reject { done?(it) }

  private
    def owner = @agent.workspace.owner

    # Her steps still to do, as she would do them.
    def asks = ASKS.slice(*missing)

    # Where she does `step`: her phone's code on /setup, signed in; Google by her link to connect Gmail with no sign-in,
    # the short one that texts whole, lasting as the welcome email's does (Agent::GmailConnect), else the app itself
    # where no such link can be made.
    def link_for(step)
      app = DurableAssistants.config(:app, :url).to_s
      return URI.join(app, Rails.application.routes.url_helpers.setup_path).to_s if step == :phone
      Agent::GmailConnect.link_for(@agent, Agent::GmailConnect::NAME, lasts: Agent::GmailConnect::LASTS) || app
    end

    def done?(step)
      case step
      when :phone then owner&.approval_phone&.confirmed? == true
      when :welcomed then (owner&.welcomed_at || owner&.welcome_emailed_at).present?
      when :google then @agent.workspace.mcp_servers.any? { it.google && it.signed_in? }
      end
    end
end
