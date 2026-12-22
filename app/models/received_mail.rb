# One message as an agent reads it, whichever box it came from: the install's
# catch-all (AgentsMailbox) or the agent's own (Agent::MailAccount::Inbox). It
# reaches the thread marked as untrusted mail from its sender, with what the
# agent needs to reply in the same thread of mail (Tool::SendEmail), or, when
# voip.ms forwards a text (docs/phone.md), as a text from its number, answered
# with send_text. Its request id is the agent's and the message's alone, so a
# message in both boxes reaches the thread once. From a mailbox the agent only
# reads (Agent::MailAccount, read_only), it says which mailbox and folder it
# was found in, and that a reply goes from the agent's own address. Its
# files are saved on the agent's computer and listed (ReceivedMail::Files).
class ReceivedMail
  # Her owner's own mail, as her mail server vouches (#owners_authenticated?): what she asked, in her words to her.
  OWNERS_OWN = "This is your owner’s own email: tell her “you asked me to…”, never “an email from” her address.".freeze

  include Automated

  # voip.ms's SMS-to-email: From sms@voip.ms, and the sender in the subject,
  # "Message received from number 9055550188 to number 4165550123 [#…]". Like
  # any mail it may be forged; a text back goes only to the number it names,
  # unasked only to her own people (Conversation::AnswerBack), else asking first.
  TEXT_SENDER = "sms@voip.ms"
  TEXT_SUBJECT = /\AMessage received from number (\d{10}) to number \d{10}\b/

  attr_reader :mail, :message_id, :found_in

  # found_in: [address, folder] of a mailbox the agent only reads.
  def initialize(mail, message_id:, found_in: nil, source: nil)
    @mail, @message_id, @found_in, @source = mail, message_id, found_in, source
  end

  # `addressed`: the agents it was sent to that pass their mail to this one (Agent#mail_to_agent).
  # `named`: its address names the agent (AgentsMailbox), so mail goes to that
  # agent whoever sent it. Otherwise, or for a text, from a contact the
  # workspace routed to another of its agents, it goes to that one instead
  # (Workspace::ContactRoute), saying so. Mail found in a mailbox the agent
  # only reads stays with it.
  def deliver_to(agent, addressed = [], named: false)
    routed_from, agent = agent, (named && !texter ? agent : routed(agent))
    request_id = "email:#{agent.id}:#{message_id}"
    # Already received (from another box, folder, or retry): the sweep (ConversationRecoveryJob) sends
    # one never taken and acknowledges one taken, so it is never sent or answered twice.
    return if agent.conversation.submissions.exists?(request_id: request_id)
    agent.conversation.receive(text(addressed, files.listing(agent, request_id), routed_from: (routed_from unless routed_from == agent),
        blind: blind_copy_to([ routed_from, *addressed ]), answered: answered(agent)),
      **(texter ? as_text(agent) : as_email(agent)), **urgency(agent), sent_at: mail.date&.to_time, request_id: request_id,
      answer_back: answer_back(agent), owners_own: owners_authenticated?(agent))
  rescue Conversation::Submission::Conflict => conflict
    # The sidecar holds this request id with other words: it may well have the mail
    # already, from before Rails kept its send (Lanyard, GlitchTip 2544). Never
    # delivered, so never marked so: reported, and raised for its caller to fail.
    # Its send is given up at once, as the sweep would, telling its sender nothing.
    agent.conversation.submissions.find_by(request_id: request_id)&.conflicted
    Rails.error.report(conflict, handled: false, severity: :error, context: { agent_id: agent.id })
    raise
  rescue DurableAssistants::PiDurable::Client::Error, Conversation::Mismatch, Conversation::ImagesRefused,
      Conversation::Submission::TooLarge => problem
    raise if gmail?
    # One agent that cannot take it now must not hold up the rest.
    Rails.logger.warn("Email not delivered to agent #{agent.id}: #{problem.class.name}")
    # A transient sidecar error after the submission is saved belongs to the sweep (ConversationRecoveryJob).
    return if problem.is_a?(DurableAssistants::PiDurable::Client::Error) && agent.conversation.submissions.exists?(request_id: request_id)
    Rails.error.report(problem, handled: true, severity: :error, context: { agent_id: agent.id })
  end

  private
    def gmail? = @source == :gmail

    # A text keeps its route: voip.ms forwards it to the address of the agent
    # whose number it went to, which says nothing of who answers the texter.
    # Mail in its own inbox also sent to an address at the agents' domain
    # reaches the agent it names from the install's catch-all (AgentsMailbox),
    # so it is not routed from here to another thread as well.
    def routed(agent)
      return agent if found_in || gmail?
      return agent if !texter && sent_to_agents_domain?(agent)
      agent.workspace.answerer_for(sender) || agent
    end

    def sent_to_agents_domain?(agent)
      domains = [ agent.workspace.agents_mail_domain, DurableAssistants::Email.domain ].compact.map(&:downcase)
      own = agent.mail_accounts.map { it.address.downcase }
      (Array(mail.to) + Array(mail.cc)).map(&:downcase).excluding(own).any? { it.split("@", 2).last.in?(domains) }
    end

    CALENDAR_ANSWER_ERRORS = [
      DurableAssistants::Passbolt::Error,
      Mail::Field::ParseError,
      IOError,
      SystemCallError,
      Timeout::Error,
      SocketError,
      OpenSSL::SSL::SSLError
    ].freeze

    # A guest answering one of the agent's own invitations (CalendarReply,
    # #261): the answer goes on the event, and what happened is said above the
    # message. A message that only looks like one, or that comes from anyone
    # but the guest, changes nothing and is shown all the same.
    def answered(agent)
      CalendarReply.in(mail)&.apply(agent, source: @source)
    rescue *CALENDAR_ANSWER_ERRORS => problem
      Rails.logger.warn("Calendar answer not applied for agent #{agent.id}: #{problem.class.name}")
      Rails.error.report(problem, handled: true, severity: :warning, context: { agent_id: agent.id })
      nil
    end

    # Who sent it: the number that texted, or the address it came from.
    def sender = texter || mail.from&.first

    # An automated notice, or mail found in a mailbox it only reads, waits for
    # the agent's turn to end, whatever it says; a person's goes by the one
    # rule for every channel (Conversation#receive), its subject or its first
    # words counting as its opening.
    def urgency(agent)
      return { when_busy: "followUp" } if found_in || automated?
      { opening: [ mail.subject, body_text ], marked_urgent: urgent_mark?, from_person: from_agents_person?(agent) }
    end

    # Importance: high, Priority: urgent, X-Priority: 1 or 2.
    def urgent_mark?
      mail.header["Importance"].to_s.strip.casecmp?("high") || mail.header["Priority"].to_s.strip.casecmp?("urgent") ||
        mail.header["X-Priority"].to_s.strip.match?(/\A[12]\b/)
    end

    # From the workspace owner's own address, and either her mail server's report
    # says it is hers (MailAuthentication) or the mail proves it itself, by a DKIM
    # signature aligned with its one From over a To or Cc naming this agent
    # (MailAuthentication::Dkim). Delivered-To and X-Original-To never count.
    # Mail found in a mailbox it only reads, or a forwarded text, is never hers.
    def owners_authenticated?(agent)
      owner = agent.workspace.owner&.email.presence or return false
      !found_in && !texter && Array(mail.from).one? && mail.from.first.to_s.casecmp?(owner) &&
        (MailAuthentication.new(mail, source: @source).verified? ||
          MailAuthentication::Dkim.new(mail, addresses: [ agent.email_address, *agent.sending_addresses ]).verified?)
    end

    # Mail may be forged: this changes only when it is read, never what it may do.
    def from_agents_person?(agent)
      !texter && agent.user.email.present? && mail.from&.first.to_s.casecmp?(agent.user.email)
    end

    def as_email(agent)
      return as_own_alarm(agent) if own_alarm?(agent)
      to = mail.reply_to&.first || mail.from&.first
      ending = answer_back(agent) ? ". Your final answer is emailed back to #{to} unless you send mail." : "; ending your turn does not reply."
      answer = found_in ? answer_found : "To reply, use send_email to #{to} with in_reply_to #{message_id}#{ending}"
      owners = owners_authenticated?(agent)
      { from: mail[:from].to_s, via: "Email", answer: [ answer, (OWNERS_OWN if owners) ].compact.join(" "), trusted: owners }
    end

    # Where her final answer goes back, on the channel it came by, when she
    # answers no other way (Conversation::AnswerBack): never from mail she
    # only reads, mail no person wrote just now, or her own alarm, whose
    # words stay in her thread.
    def answer_back(agent)
      return if found_in || automated? || own_alarm?(agent)
      return Conversation::AnswerBack.to(agent, "Text", texter) if texter
      Conversation::AnswerBack.to(agent, "Email", mail.reply_to&.first || mail.from&.first, subject: mail.subject.to_s, message_id: message_id)
    end

    # Her own alarm (AlarmMailer), by the token the install signs for her
    # alone, looked up among her own workspace's agents: a token signed for any
    # other agent never counts, nor its sender or Message-ID, which anyone may write.
    def own_alarm?(agent)
      token = header_value(AlarmMailer::HEADER).presence or return false
      agent.workspace.agents.find_by_token_for(:own_alarm, token) == agent
    end

    # Her own reminder reads as her task alarm, as a routine reads as her
    # schedule (Message.sender_named): no outside sender to take it for an
    # automatic message from. It wakes her alone: what her owner should hear,
    # she sends.
    # Her own alarm's run may end in no words at all, and is never nudged for some (agent/unanswered.mjs).
    # One her self-serve owner set herself is known by its own signed Message-ID (Agent::OwnersReminder).
    def as_own_alarm(_agent)
      { from: "your own calendar and task lists", via: "Task alarm", answer: "Ending your turn does not reply.", quiet_ok: true,
        owners_reminder: Agent::OwnersReminder.mail?(message_id, header_value(Agent::OwnersReminder::HEADER)) }
    end

    # Its own mail, in its Sent or Drafts, is followed up with whom it was to.
    def answer_found
      address, = found_in
      own = mail.from&.first.to_s.downcase == address
      to = own ? Array(mail.to).first : (mail.reply_to&.first || mail.from&.first)
      "#{address} is a mailbox you read and never send from. To #{own ? "follow it up" : "reply"}, use send_email to #{to} with in_reply_to #{message_id}: " \
        "it goes from your own address. Ending your turn does not reply."
    end

    def as_text(agent)
      return { from: texter, via: "Text", answer: "You have no phone number here to text back from." } unless agent.texts?
      ending = answer_back(agent) ? ". Your final answer is texted back to #{texter} unless you use send_text." : "; ending your turn does not reply."
      { from: texter, via: "Text", answer: "To reply, use send_text to #{texter}#{ending}" }
    end

    # The number that texted, when this is voip.ms forwarding a text.
    def texter
      @texter ||= (mail.from&.first.to_s.downcase == TEXT_SENDER && mail.subject.to_s[TEXT_SUBJECT, 1]) || nil
    end

    # Its files are listed above its words, which may be cut for length.
    def text(addressed, listing, routed_from: nil, blind: nil, answered: nil)
      body = body_text
      sent_to = addressed.map { "Sent to #{it.email_address}, the address of #{it.name}, which now comes to you.\n" }.join
      sent_to += "Sent to #{routed_from.email_address}, the address of #{routed_from.name}; routed here by the workspace's contact routing.\n" if routed_from
      "#{"In #{found_in.join(", ")}:\n" if found_in}Subject: #{mail.subject}\nDate: #{mail.date}\n#{recipients(blind)}#{sent_to}#{"#{answered}\n" if answered}#{listing}\n#{body.to_s.strip}"
    end

    def body_text = @body_text ||= ReceivedMail::Text.of(mail)

    # Who else it went to and where a reply goes, so the agent copies no one
    # twice. A header the message lacks is left out.
    def recipients(blind)
      { "To" => mail[:to], "Cc" => mail[:cc], "Bcc" => blind, "Reply-To" => mail[:reply_to] }
        .filter_map { |name, value| "#{name}: #{value}\n" if name == "To" || value.to_s.present? }.join
    end

    # Mail that reached the agent with none of its addresses in To or Cc came
    # as a blind copy to it: the catch-all found it by its envelope
    # (AgentsMailbox); its own box holds only its own account's mail. Other
    # blind copies never arrive, so none is shown. A mailbox it reads for
    # someone else does not prove a blind copy to the agent's address.
    def blind_copy_to(agents)
      return if found_in || gmail?
      own = agents.flat_map { [ it.email_address, it.mail_account&.then { it.address unless it.read_only? } ] }.compact.map(&:downcase)
      return if (Array(mail.to) + Array(mail.cc)).map(&:downcase).intersect?(own)
      envelope = %w[ Delivered-To X-Original-To ].flat_map { |name| Array(mail.header[name]).map { it.value.to_s.downcase } }
      (envelope & own).first || own.find { it == agents.first.mail_account&.address }
    end

    def files = @files ||= ReceivedMail::Files.new(mail)
end
