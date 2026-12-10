# One approval card offered by text (Conversation::Notifiable#notify_needs_you):
# to one member's confirmed phone (ApprovalPhone), from the agent's own number,
# answered "YES {code}" or "NO" (ApprovalText::Reply), each reply read back
# from voip.ms by its id, and read once. As a notice does, the
# text holds only the agent's name and the card's title, never the call's
# arguments; the ask may also carry a one-time link to the agent's screen
# (ScreenPass), for ten minutes, while it can be shared. Its code and the card's version as it was sent bind a YES to
# this card (checked by Invocation#approve!): a card that has changed, or
# been answered elsewhere, is not allowed from a text. NO needs no code, as declining is always safe.
class ApprovalText < ApplicationRecord
  LASTS = 30.minutes
  TRIES = 3
  YES = /\A\W*yes\W*(\d{4})\W*\z/i
  NO = /\A\W*no\b/i
  # A text that starts with yes or no is an answer; any other words are a
  # message to the agent (Agent::IncomingText), and never a try.
  ANSWER = /\A\W*(yes|no)\b/i

  belongs_to :invocation
  belongs_to :user
  belongs_to :agent

  self.filter_attributes += %i[ code ]
  encrypts :code, support_unencrypted_data: false

  # Each small approval card, to each member who may answer it, once.
  def self.offer(invocation, user)
    return unless offered?(invocation, user)

    text = create!(invocation: invocation, user: user, agent: invocation.agent, code: format("%04d", SecureRandom.random_number(10_000)),
      version: Invocation::Card.new(invocation).version, expires_at: [ LASTS.from_now, invocation.expires_at ].compact.min)
    ApprovalTextJob.perform_later(text, "ask")
  rescue ActiveRecord::RecordNotUnique
    nil
  end

  def self.offered?(invocation, user)
    # The install's account only: a reply is read back from it (Voipms.received_text).
    invocation.asks == :approval && Invocation::Card.new(invocation).small? && invocation.agent.texts? && invocation.agent.voipms_account.nil? &&
      user.approval_phone&.confirmed? == true
  end

  def open? = answered_at.nil? && expires_at.future? && attempts < TRIES

  # What the person texted back, voip.ms's id for it, applied; the kind of
  # text to answer it with, :read for the same text again (its callback
  # twice) or an older yes or no, or nil when it answers nothing: other
  # words, or an older text, which reach the agent's thread.
  def answer(message, id:)
    with_lock do
      next :read if id == last_reply_id
      next (:read if answer_shaped?(message.to_s)) if last_reply_id && id < last_reply_id

      update!(last_reply_id: id)
      judge(message.to_s)
    end
  end

  # The ask, one text within one SMS whatever the names (Voipms.parts): a part
  # with the code that comes late or alone must still read whole. For a card
  # that needs the screen (a saved sign-in, filled in the agent's browser:
  # Tool.on_screen?) while it can be shared, a second text, of its own, with a
  # one-time link to it (ScreenPass) for the next ten minutes. Issued as the text goes, so its
  # token is kept nowhere but in the text. A text is plain SMS: whoever reads
  # the phone, or its lock-screen preview, can open the screen for those ten
  # minutes, more than one approval's YES code reaches (a product call).
  def ask
    return [ body("ask") ] unless screen_card? && invocation.conversation.shareable_screen? && DurableAssistants.config(:app, :url).present?
    _, token = ScreenPass.issue!(invocation.conversation, by: user)
    [ body("ask"), "See #{agent.name}'s screen live for 10 minutes: #{screen_link(token)}" ]
  end

  def body(kind)
    case kind
    when "ask" then asking
    when "yes" then named("Got it. #{agent.name} is going ahead.", she: "Got it. She's going ahead.")
    when "no" then named("OK, #{agent.name} won't go ahead.", she: "OK, she won't go ahead.")
    when "wrong" then "That code doesn't match. Reply YES #{code} to allow it, or NO."
    when "unreadable" then "Sorry, I didn't catch that. Reply YES #{code} to allow it, or NO."
    when "expired" then named("That ask expired, so #{agent.name} didn't go ahead.", she: "That ask expired, so she didn't go ahead.")
    end
  end

  private
    # Nothing back to a card already decided, here or on the web, nor to a
    # text that doesn't start with yes or no: the person is texting the agent
    # about something else, and it reaches the thread. Anyone can send a text
    # that seems to come from the person's number, so the replies are bounded
    # too: every yes or no that isn't a right answer counts toward TRIES, and
    # an ask that is over says "expired" once, then nothing.
    def judge(message)
      yes, no = YES.match(message), NO.match?(message)
      return if decided?
      return (close("expired") if yes || no) unless live?
      return unless answer_shaped?(message)

      if no
        "no" if decide { invocation.deny!(by: user) }
      elsif !yes
        tried "unreadable"
      elsif !ActiveSupport::SecurityUtils.secure_compare(code, yes[1])
        tried "wrong"
      else
        decide { invocation.approve!(by: user, version: version) } ? "yes" : "expired"
      end
    end

    # The approved words with the name while they fit one SMS part, else "she": never cut.
    def named(words, she:) = DurableAssistants::Voipms.parts(words).one? ? words : she

    # A yes or no, with or without its code: never the agent's to read.
    def answer_shaped?(message) = YES.match?(message) || ANSWER.match?(message)

    def decided? = answered_at.present? || (!invocation.answerable? && !invocation.expires_at&.past?)
    def live? = open? && invocation.answerable?

    # A built-in's, by its name, so a connector never qualifies.
    def screen_card? = Tool::Catalog.built_in(invocation.tool_name)&.on_screen? == true

    def screen_link(token)
      URI.join(DurableAssistants.config(:app, :url).to_s, Rails.application.routes.url_helpers.screen_pass_path(token)).to_s
    end

    # "Allow Robin to send email? Reply YES 1234 or NO.", the name and the
    # action cut to fit one SMS.
    def asking
      words = "Reply YES #{code} or NO."
      name = agent.name.truncate(16)
      room = DurableAssistants::Voipms::SMS_LIMIT - "Allow #{name} to ? #{words}".length
      "Allow #{name} to #{action.truncate(room)}? #{words}"
    end

    # The card's title as a verb: "Allow send email?" says "send email".
    def action
      title = Invocation::Card.new(invocation).title.to_s.delete_prefix("Allow ").delete_suffix("?").squish
      (title[0].to_s.downcase + title[1..].to_s).truncate(80)
    end

    # Answered, either way: one text decides at most once.
    def decide
      yield
      true
    rescue Invocation::Conflict, Invocation::NotTheApprover, Invocation::StaleApproval
      false
    ensure
      update!(answered_at: Time.current)
    end

    def tried(kind)
      increment!(:attempts)
      open? ? kind : close("expired")
    end

    # Over: nothing more is said to a text for it.
    def close(kind)
      update!(answered_at: Time.current)
      kind
    end
end
