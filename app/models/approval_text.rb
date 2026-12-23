# One approval card offered by text (Conversation::Notifiable#notify_needs_you):
# to one member's confirmed phone (ApprovalPhone), from the agent's own number,
# answered "YES {code}" or "NO" (ApprovalText::Reply), each reply read back
# from voip.ms by its id, and read once. As a notice does, the
# text holds only the agent's name and the card's title, never the call's
# arguments; the ask may also carry a one-time link to the agent's screen
# (ScreenPass), for ten minutes, while it can be shared. Its code and the card's version as it was sent bind a YES to
# this card (checked by Invocation#approve!): a card that has changed, or
# been answered elsewhere, is not allowed from a text. NO needs no code, as declining is always safe.
# A question (ApprovalText::Question) goes the same way, whole: any reply
# while it is open is its answer. So does a message whose provider can't say
# whether it went (ApprovalText::Went), answered WENT or DIDN'T. Which of the
# three a text is, its call says (#kind); only an approval's code is texted or checked.
class ApprovalText < ApplicationRecord
  LASTS = 30.minutes
  # The least of the action an ask by text shows (#asking): before it is cut, the agent's name gives way.
  ACTION_FLOOR = 24
  # Whether a message went stays for a person to say; a day's texts may answer it.
  WENT_LASTS = 1.day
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

  # Each small approval card, question, or message unknown whether it went,
  # to each member who may answer it, once. One text a call and person: a
  # send texted for its approval is the same text asking whether it went.
  def self.offer(invocation, user)
    return unless offered?(invocation, user)

    kind = kind_of(invocation)
    text = find_or_initialize_by(invocation: invocation, user: user)
    return if text.persisted? && kind != :dispatch

    expires_at = { dispatch: WENT_LASTS.from_now, question: invocation.expires_at }.fetch(kind) { [ LASTS.from_now, invocation.expires_at ].compact.min }
    text.update!(agent: invocation.agent, code: format("%04d", SecureRandom.random_number(10_000)),
      version: Invocation::Card.new(invocation).version, expires_at: expires_at, answered_at: nil, attempts: 0)
    ApprovalTextJob.perform_later(text, "ask")
  rescue ActiveRecord::RecordNotUnique
    nil
  end

  def self.offered?(invocation, user)
    # Turning on setup tools is allowed only signed in (Approval::ToolEnable): never by text.
    return false if invocation.tool_enable?

    # The install's account only: a reply is read back from it (Voipms.received_text).
    # Card texts, every kind, are opt-in per person: only on Then text me (users.when_missed), which ticking the texting box
    # for her cell picks (ApprovalPhone#text_cards_on). Otherwise cards stay in the app and by email. Only where no
    # device of hers gets the card, or the agent is headless (Delivery.sends_on?).
    texted = case kind_of(invocation)
    when :dispatch then true
    when :question then invocation.answerable?
    else invocation.asks == :approval && Invocation::Card.new(invocation).small?
    end
    texted && user.when_missed_text? && invocation.agent.texts_out? && invocation.agent.voipms_account.nil? &&
      user.approval_phone&.textable? == true && Delivery.sends_on?(user, invocation.agent)
  end

  def self.kind_of(invocation)
    if invocation.dispatch&.needs_person_check? then :dispatch
    elsif invocation.asks == :question then :question
    else :approval
    end
  end

  # The kind of text a reply can only answer: a YES with a code, an approval;
  # WENT or DIDN'T, a dispatch. Nil for words any kind may take.
  def self.answered_by(message)
    if YES.match?(message) then :approval
    elsif !ApprovalText::Went.answer(message).nil? then :dispatch
    end
  end

  def kind = self.class.kind_of(invocation)
  def question? = kind == :question
  def dispatch? = kind == :dispatch

  def open? = answered_at.nil? && expires_at.future? && attempts < TRIES
  def live? = open? && invocation.answerable?
  def matches_code?(given) = ActiveSupport::SecurityUtils.secure_compare(code, given.to_s)

  # What the person texted back, by voip.ms's id for it or Telnyx's
  # ("telnyx:<id>"), applied; the kind of text to answer it with, :read for
  # the same text again (its callback twice) or an older yes or no, or nil
  # when it answers nothing: other words, or an older text, which reach the
  # agent's thread. Only voip.ms's ids, numbers, rise: Telnyx's have no order.
  def answer(message, id:)
    with_lock do
      next :read if replied?(id)
      next (:read if answer_shaped?(message.to_s)) if older?(id)

      update!(last_reply_id: id.to_s)
      judge(message.to_s)
    end
  end

  # Whether `id` is the reply this text last read.
  def replied?(id) = last_reply_id.present? && last_reply_id.to_s == id.to_s

  # The ask, one text within one SMS whatever the names (Voipms.sms?): an ask
  # with the code must arrive whole. For a card
  # that needs the screen (a saved sign-in, filled in the agent's browser:
  # Tool.on_screen?) while it can be shared, a second text, of its own, with a
  # one-time link to it (ScreenPass) for the next ten minutes. Issued as the text goes, so its
  # token is kept nowhere but in the text. A text is plain SMS: whoever reads
  # the phone, or its lock-screen preview, can open the screen for those ten
  # minutes, more than one approval's YES code reaches (a product call).
  def ask
    return [ asked_question.ask ] if question?
    return [ ApprovalText::Went.new(invocation.dispatch).ask ] if dispatch?
    return [ body("ask") ] unless screen_card? && invocation.conversation.shareable_screen? && DurableAssistants.config(:app, :url).present?
    _, token = ScreenPass.issue!(invocation.conversation, by: user)
    [ body("ask"), screen_text(token) ]
  end

  # The second text, with its one-time link: also the filed campaign's sample of one (Telnyx::CampaignPayload).
  def screen_text(token) = "See #{agent.name}'s screen live for 10 minutes: #{screen_link(token)}"

  def body(kind)
    case kind
    when "ask" then asking
    when "yes" then named("Got it. #{agent.name} is going ahead.", she: "Got it. She's going ahead.")
    when "no" then named("OK, #{agent.name} won't go ahead.", she: "OK, she won't go ahead.")
    when "wrong" then "That code doesn't match. Reply YES #{code} to allow it, or NO."
    when "unreadable" then "Sorry, I didn't catch that. Reply YES #{code} to allow it, or NO."
    when "answered" then named("Got it. #{agent.name} has your answer.", she: "Got it. She has your answer.")
    when "went" then named("Got it. #{agent.name} knows it went.", she: "Got it. She knows it went.")
    when "not_sent" then named("Got it. #{agent.name} knows it didn't go.", she: "Got it. She knows it didn't go.")
    when "again" then asked_question.again
    when "expired" then question? ? "That question is closed here. Answer it in the app." : named("That ask expired, so #{agent.name} didn't go ahead.", she: "That ask expired, so she didn't go ahead.")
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
      return judge_answer(message) if question?
      return judge_went(message) if dispatch?
      yes, no = YES.match(message), NO.match?(message)
      # A card decided elsewhere: her YES with a code is still the card's, answered and said nothing to; any other words, a no
      # among them, are hers to say to her agent.
      return (close(:read) if yes) if decided?
      return (close("expired") if yes || no) unless live?
      return unless answer_shaped?(message)

      if no
        "no" if decide { invocation.deny!(by: user) }
      elsif !yes
        tried "unreadable"
      elsif !matches_code?(yes[1])
        tried "wrong"
      else
        decide { invocation.approve!(by: user, version: version) } ? "yes" : "expired"
      end
    end

    # Any words while the question is open; numbers that pick nothing offered are a try.
    def judge_answer(message)
      return if !live? || message.blank?
      answer = asked_question.answer(message) or return tried("again")
      "answered" if decide { invocation.answer!(**answer, by: user) }
    end

    # WENT or DIDN'T, said once, here or on the web; any other words are for the agent.
    def judge_went(message)
      went = ApprovalText::Went.answer(message)
      return if went.nil? || !open?

      closed = invocation.dispatch.close(went: went, by: user)
      update!(answered_at: Time.current)
      (went ? "went" : "not_sent") if closed
    end

    def asked_question = ApprovalText::Question.new(invocation)

    # The approved words with the name while they fit one SMS, else "she": never cut.
    def named(words, she:) = DurableAssistants::Voipms.sms?(words) ? words : she

    # A voip.ms id before the last one read; never a Telnyx id, nor a mix.
    def older?(id)
      digits = /\A\d+\z/
      last_reply_id.to_s.match?(digits) && id.to_s.match?(digits) && id.to_i < last_reply_id.to_i
    end

    # A yes or no, with or without its code: never the agent's to read.
    def answer_shaped?(message) = YES.match?(message) || ANSWER.match?(message)

    def decided? = answered_at.present? || (!invocation.answerable? && !invocation.expires_at&.past?)

    # A built-in's, by its name, so a connector never qualifies.
    def screen_card? = Tool::Catalog.built_in(invocation.tool_name)&.on_screen? == true

    def screen_link(token)
      URI.join(DurableAssistants.config(:app, :url).to_s, Rails.application.routes.url_helpers.screen_pass_path(token)).to_s
    end

    # "Acorn: Allow Robin to send email? Reply YES 1234 or NO.": the install's
    # name first, as the 10DLC account-notification sample shows it, the whole one SMS as it is sent (Voipms.sms?): 160 in GSM-7, 70
    # past it. The action is what the person allows, so it keeps ACTION_FLOOR
    # of its words: the agent's name gives way first, then she is "her" (as
    # #named says she), and only then is the action cut.
    def asking
      brand, words, action = "#{DurableAssistants.config(:app, :name).to_s.truncate(30)}: ", "? Reply YES #{code} or NO.", self.action
      ask = ->(name, room) { "#{brand}Allow #{name} to #{action.truncate(room)}#{words}" }
      floor = [ action.length, ACTION_FLOOR ].min
      name = 16.downto(8).map { agent.name.truncate(it) }.uniq.find { DurableAssistants::Voipms.sms?(ask.(it, floor)) } || "her"
      room = action.length
      room -= 1 until room <= 3 || DurableAssistants::Voipms.sms?(ask.(name, room))
      ask.(name, room)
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
