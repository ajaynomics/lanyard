# Her final words, sent back on the channel a person's message came in on,
# when her run on it ends in words alone and she answered no other way
# (Conversation#answer_back): mail through AnswerBackMailer, in its thread, as
# send_email sends it; a text by SMS from her number, in standalone SMS parts
# past one SMS, as send_text sends it. Once, however often the end of the run
# is replayed.
#
# Unasked, and only to her own people: a member of her workspace, save a
# member who hears only from another of its agents
# (Workspace#barred_member). Never where she
# is set to ask before every email or text (Tool::AsksEverySend), never mail
# no person wrote just now (ReceivedMail::Automated) or her own alarm, whose
# words stay in her thread (ReceivedMail#answer_back); never a number that
# texted her STOP (Agent#texts_stopped?), and never a short code:
# a contact is an address or ten digits (Workspace::Contact).
#
# Never to an agent: two answering each other would go on for ever, each
# text paid for. None goes to any agent's address or number here, and its
# mail says it is automatic (RFC 3834), which stops one elsewhere. Its texts
# count against send_text's DAILY_LIMIT (Tool::SendText.sent_today), and at
# it none goes.
class Conversation::AnswerBack
  TOOLS = { "Email" => "send_email", "Text" => "send_text" }.freeze
  TRIES = 3 # sends of a text part voip.ms refuses (Voipms.send_text)
  # The approved words, texted before her screen link when that was all her run did (#text_answer). The screen
  # opens for whoever is signed in through the install's provider, so the line names it.
  def self.screen_line = "Here's my screen. Open it within 10 minutes, signed in to #{DurableAssistants::Oidc.label}."
  # Calls that answered on that channel already: mail sent or drafted, a text sent.
  ANSWERED = { "Email" => /\A(?:send_email|save_draft)\z|__send_(?:message|draft)\z/, "Text" => /\Asend_text\z/ }.freeze

  # Where her answer to `contact` goes back `via` its channel, kept on the
  # message's submission (Conversation#receive); nil where it goes nowhere.
  def self.to(agent, via, contact, **thread)
    to = Workspace::Contact.normalize(contact) or return
    return if agent.asks_every_send?(TOOLS.fetch(via)) || (via == "Text" && (!agent.texts_out? || agent.texts_stopped?(to)))
    workspace = agent.workspace
    return if workspace.barred_member(agent, [ to ]) || agents?(to)
    { "via" => via, "to" => to, **thread.stringify_keys } if workspace.answerer_for(to) == agent || member?(workspace, to)
  end

  # The channels whose turns have no one to answer: her own alarm and her
  # routines. Every other channel has its own way back, or none: a Helper's
  # or a Workflow's answer goes to the turn that started it.
  HEADLESS_CHANNELS = [ "Task alarm", "Routine" ].freeze
  # A headless text opens with it, so it reads as a reminder, not out of nowhere. GSM-7.
  REMINDER = "Reminder: "

  # With headless delivery (Delivery), where her final words go when the turn
  # had no one to answer (HEADLESS_CHANNELS): to her owner, by text to her
  # confirmed phone, else by email; nowhere past .to's refusals. Words typed in
  # the app, and every other channel, are answered as always.
  def self.headless(submission)
    agent = submission.conversation.agent
    owner = agent.workspace.owner
    return unless owner && submission.channel.in?(HEADLESS_CHANNELS) && Delivery.for(agent.workspace, agent).headless?
    phone = owner.approval_phone&.then { it.number if it.textable? }
    (to(agent, "Text", phone) if phone) || to(agent, "Email", owner.email, headless: true)
  end

  # Where her words on `submission` go back: its own answer back, else the
  # headless one (.headless), kept on it so its text counts against the day's
  # and its job finds it. Nil where they go nowhere. A turn with no one to
  # answer that the sweep settled (`swept`) goes nowhere in any mode: its
  # words arriving late would be a replay.
  def self.owed(submission, swept: false)
    return if swept && submission.channel.in?(HEADLESS_CHANNELS)
    submission.answer_back || headless(submission)&.tap { submission.update!(answer_back: it) }
  end

  # Headless mail answers no message of hers, so it is titled with its words'
  # own first sentence, cut at a word to SUBJECT_LIMIT; one that says too
  # little to stand alone gives way to a plain note from her.
  SUBJECT_LIMIT = 60
  # Fewer words say too little to stand alone: "Done.", "All done.".
  SUBJECT_WORDS = 3

  def self.headless_subject(words, agent)
    sentence = Message.plain_text(Array(words).first).split(/(?<=[.!?])\s/, 2).first.to_s
    length = -1
    cut = sentence.split.take_while { (length += it.length + 1) <= SUBJECT_LIMIT }.join(" ")
    cut.scan(/\p{L}+/).size >= SUBJECT_WORDS ? cut : "A note from #{agent.name}"
  end

  def self.member?(workspace, contact)
    workspace.member_contact?(contact) ||
      ApprovalPhone.person_in(workspace, contact).present?
  end

  # Whether `contact` is the address or number of any agent on the install.
  def self.agents?(contact)
    return Agent.exists?(phone_number: contact) unless contact.include?("@") # tenancy-ok: a number belongs to one agent install-wide
    name, domain = contact.split("@", 2)
    Agent::MailAccount.exists?(address: contact) || # tenancy-ok: any agent's own account, whoever owns it
      [ *Agent.where(email_name: name).or(Agent.once_at(name)), Agent.addressed_by_handle(name) ].compact # tenancy-ok: an address names its agent, whoever owns it
        .any? { domain.in?([ it.workspace.agents_mail_domain, DurableAssistants::Email.domain ]) }
  end

  # `back`: where it goes, the submission's own by default.
  # `also`: the same person's earlier messages on the same channel, answered by this one's answer.
  def initialize(submission, back = submission.answer_back, also: [])
    @submission, @back, @also = submission, back, also
    @via, @to = back.values_at("via", "to")
  end

  # Sends `reply`, the run's last message, back once: mail now, a text by its job.
  def deliver(reply)
    return if reply.content.blank? || answered? || !claimed?
    @via == "Text" ? AnswerBackJob.perform_later(@submission, reply) : email(with_plan_line(reply.content, curly: true))
  end

  # Not sent, as something of someone else's was open when she wrote it (Conversation::TheirsAlone): she is told, once a
  # message, since she was told her final answer goes to them.
  def held_back
    return if answered? || (@via == "Text" && @submission.conversation.agent.texts_stopped?(@to))
    AnswerHeldBackJob.perform_later(@submission, TOOLS.fetch(@via), @to)
  end

  # Said in her place when her run on the message said nothing it could send, or failed (Conversation#answer_back).
  # It names the install's support address only when one is set: unset, config/app.yml gives NO_SUPPORT_ADDRESS.
  NO_SUPPORT_ADDRESS = "support@example.com"

  def self.unfinished_line
    address = support_address
    return "I hit a problem and couldn't finish that. Please send it again." if address.nil?
    "I hit a problem and couldn't finish that. Please send it again, and if it still fails, write to #{address}."
  end

  # The install’s support address, or nil where none is set (DurableAssistants.config reads a blank one as nil).
  def self.support_address = DurableAssistants.config(:app, :support_address).then { it unless it == NO_SUPPORT_ADDRESS }

  def unfinished
    say(text: self.class.unfinished_line, email: self.class.unfinished_line, subject: nil) unless answered?
  end

  # The app's own words in place of hers, sent back once, now: why her run
  # never started (Conversation::Notifiable). By email, its own
  # subject and lines, kept as written.
  def say(text:, email:, subject:)
    @via == "Text" ? text(text) : email(email, subject: subject, body_format: nil) if claimed?
  end

  # Her final words back by text (AnswerBackJob). When all her run did was
  # get her screen link (Tool::ScreenLink), it goes as two texts, screen_line
  # and the bare link, not her words around it, which could run to seven.
  # A headless turn's words open with REMINDER (#text); the app's own (#say) don't.
  def text_answer(words)
    link = screen_link
    text(link ? [ self.class.screen_line, link ] : words, plan_line: true, reminder: !link && @submission.channel.in?(HEADLESS_CHANNELS))
  end

  # From her number, one SMS while it fits or one MMS up to her carrier's
  # TEXT_LIMIT (Agent#carrier), each item cut to it;
  # distinct items (such as screen_line and screen_link) go PART_GAP apart. A
  # text voip.ms refuses is sent again up to TRIES in all; one that went, or
  # may have, never is, as a text must not go twice. Still one text against the
  # day's twenty. One that didn't go, or may not have, she is told of (AnswerBackReportJob).
  # `reminder`: her words, the first item, open with REMINDER, once, in plain text before the cut.
  def text(words, plan_line: false, reminder: false)
    agent = @submission.conversation.agent
    return if !agent.texts_out? || agent.texts_stopped?(@to)
    words = with_plan_line(words, curly: false) if plan_line
    body = Array(words).map { Message.text_body(it) }
    body[0] = "#{REMINDER}#{body[0]}" if reminder && !body[0].match?(/\A#{REMINDER.strip}/i)
    body = body.map { it.truncate(agent.carrier::TEXT_LIMIT) }
    agent.text(to: @to, body: body, tries: TRIES, because: @submission)
  rescue DurableAssistants::Carrier::Error => error
    Rails.error.report(error, handled: true)
    note = if error.partial?
      "#{error.sent_parts} of the parts of your answer texted back to #{@to} went, and the rest was refused: #{error.message}"
    else
      "Your answer texted back to #{@to} was not sent: #{error.message}"
    end
    AnswerBackReportJob.perform_later(@submission, note)
  rescue DurableAssistants::Carrier::Unconfirmed => error
    Rails.error.report(error, handled: true)
    AnswerBackReportJob.perform_later(@submission, "Your answer texted back to #{@to} may or may not have gone (#{error.message}). " \
      "Don't text it again.")
  end

  private
    # Her first answer of the day to her owner, on the lent plan, carries
    # the plan's line under it (Agent::BasicPlan.daily): an email as its last
    # paragraph, a text as one more text after it. Only once it is going,
    # and only to her owner, so no one else's answer spends her day's line.
    def with_plan_line(words, curly:)
      line = Agent::BasicPlan.daily(@submission.conversation.agent, curly:) if owners?
      return words unless line
      @via == "Text" ? [ *words, line ] : "#{words}\n\n#{line}"
    end

    # Her workspace owner's own message: her confirmed mobile (ApprovalPhone), or her mail authenticated as hers.
    def owners?
      workspace = @submission.conversation.agent.workspace
      return false unless workspace.owner
      @via == "Text" ? ApprovalPhone.person_in(workspace, @to) == workspace.owner : @submission.owners_own?
    end

    # Within the day's texts, and the first to answer this message; those it
    # answers too are claimed with it, so none is answered again.
    def claimed?
      return false if @via == "Text" && Tool::SendText.sent_today(@submission.conversation.agent) >= Tool::SendText::DAILY_LIMIT
      @submission.class.transaction do
        (@submission.class.where(id: @submission.id, answered_back_at: nil).update_all(answered_back_at: Time.current) == 1).tap do |claimed|
          @submission.class.where(id: @also.map(&:id), answered_back_at: nil).update_all(answered_back_at: Time.current) if claimed && @also.any?
        end
      end
    end

    # The link, where screen_link was her run's only call that succeeded.
    def screen_link
      calls = @submission.conversation.invocations.where(created_at: @submission.created_at.., state: "succeeded").to_a
      calls.sole.result&.dig("link") if calls.one? && calls.sole.tool_name == "screen_link"
    end

    # A call on this channel to this person, or to nobody it can name (a Gmail draft sent, say), answered.
    def answered?
      target = Workspace::Contact.normalize(@to) || @to
      @submission.conversation.invocations.where(created_at: @submission.created_at..)
        .select { it.tool_name.match?(ANSWERED.fetch(@via)) }
        .any? { (to = it.recipients.filter_map { Workspace::Contact.normalize(it) }).empty? || to.include?(target) }
    end

    def email(words, subject: nil, body_format: "markdown")
      subject ||= if @back["headless"] then self.class.headless_subject(words, @submission.conversation.agent)
      else @back["subject"].then { it.to_s.match?(/\Are:/i) ? it : "Re: #{it}" }
      end
      AnswerBackMailer.message_from(@submission.conversation.agent, to: [ @to ], subject: subject,
        body: words, in_reply_to: @back["message_id"], body_format: body_format, auto_replied: true).deliver_later
    end
end
