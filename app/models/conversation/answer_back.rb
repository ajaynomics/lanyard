# Her final words, sent back on the channel a person's message came in on,
# when her run on it ends in words alone and she answered no other way
# (Conversation#answer_back): mail through AgentMailer, in its thread, as
# send_email sends it; a text by SMS from her number, in standalone SMS parts
# past one SMS, as send_text sends it. Once, however often the end of the run
# is replayed.
#
# Unasked, and only to her own people: a member of her workspace, save a
# member who hears only from another of its agents
# (Workspace#barred_member). Never where she
# is set to ask before every email or text (Tool::AsksEverySend), never mail
# no person wrote just now (ReceivedMail::Automated) or her own alarm, whose
# words stay in her thread (ReceivedMail#answer_back), never a number that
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
    return if agent.asks_every_send?(TOOLS.fetch(via)) || (via == "Text" && (!agent.texts? || agent.texts_stopped?(to)))
    workspace = agent.workspace
    return if workspace.barred_member(agent, [ to ]) || agents?(to)
    { "via" => via, "to" => to, **thread.stringify_keys } if workspace.answerer_for(to) == agent || member?(workspace, to)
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

  def initialize(submission)
    @submission = submission
    @via, @to = submission.answer_back.values_at("via", "to")
  end

  # Sends `reply`, the run's last message, back once: mail now, a text by its job.
  def deliver(reply)
    return if reply.content.blank? || answered? || !claimed?
    @via == "Text" ? AnswerBackJob.perform_later(@submission, reply) : email(with_plan_line(reply.content, curly: true))
  end

  # The app's own words in place of hers, sent back once, now: why her run
  # never started (Conversation#stop_for_no_plan). By email, its own
  # subject and lines, kept as written.
  def say(text:, email:, subject:)
    @via == "Text" ? text(text) : email(email, subject: subject, body_format: nil) if claimed?
  end

  # Her final words back by text (AnswerBackJob). When all her run did was
  # get her screen link (Tool::ScreenLink), it goes as two texts, screen_line
  # and the bare link, not her words around it, which could run to seven.
  def text_answer(words)
    text(screen_link ? [ self.class.screen_line, screen_link ] : words, plan_line: true)
  end

  # From her number, in parts past one SMS; several texts go
  # in order, as one run of parts. A part voip.ms refuses, so nothing
  # went, is sent again up to TRIES in all; one that went, or may have, never
  # is, as a text must not go twice. Still one text against the day's twenty.
  # One that didn't go, or may not have, she is told of (AnswerBackReportJob).
  def text(words, plan_line: false)
    agent = @submission.conversation.agent
    return if !agent.texts? || agent.texts_stopped?(@to)
    words = with_plan_line(words, curly: false) if plan_line
    body = Array(words).map { Message.text_body(it).truncate(DurableAssistants::Voipms::TEXT_LIMIT) }
    agent.text(to: @to, body: body, tries: TRIES, reply: true)
  rescue DurableAssistants::Voipms::Error => error
    Rails.error.report(error, handled: true)
    AnswerBackReportJob.perform_later(@submission, "Your answer texted back to #{@to} was not sent: #{error.message}")
  rescue DurableAssistants::Voipms::Unconfirmed => error
    Rails.error.report(error, handled: true)
    AnswerBackReportJob.perform_later(@submission, "Your answer texted back to #{@to} may or may not have gone (#{error.message}). " \
      "Don't text it again.")
  end

  private
    # Her first answer of the day to her owner, on the basic plan, carries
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

    # Within the day's texts, and the first to answer this message.
    def claimed?
      return false if @via == "Text" && Tool::SendText.sent_today(@submission.conversation.agent) >= Tool::SendText::DAILY_LIMIT
      @submission.class.where(id: @submission.id, answered_back_at: nil).update_all(answered_back_at: Time.current) == 1
    end

    # The link, where screen_link was her run's only call that succeeded.
    def screen_link
      calls = @submission.conversation.invocations.where(created_at: @submission.created_at.., state: "succeeded").to_a
      calls.sole.result&.dig("link") if calls.one? && calls.sole.tool_name == "screen_link"
    end

    def answered?
      @submission.conversation.invocations.where(created_at: @submission.created_at..).pluck(:tool_name).any? { it.match?(ANSWERED.fetch(@via)) }
    end

    def email(words, subject: nil, body_format: "markdown")
      subject ||= @submission.answer_back["subject"].then { it.to_s.match?(/\Are:/i) ? it : "Re: #{it}" }
      AgentMailer.message_from(@submission.conversation.agent, to: [ @to ], subject: subject,
        body: words, in_reply_to: @submission.answer_back["message_id"], body_format: body_format, auto_replied: true).deliver_later
    end
end
