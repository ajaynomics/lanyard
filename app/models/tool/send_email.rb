# Sends mail from the agent's own address: its address here, or its own mail
# account's (Agent::MailAccount). Mail to the install's admitted
# people goes at once; to anyone else the person approves the exact message
# first, as with any tool that reaches outside. Files from the agent's
# computer go with it: the card names each, and the approval holds to their
# bytes, so a file changed after it is approved asks again. Mail is sent
# once (Tool::SendsMailOnce): a server that takes it and never answers is
# asked nothing more, and its own account's Sent folder is looked in. With
# more than one address of its own, it may name the one a message goes from
# (#618); asking is the same whichever it names.
class Tool::SendEmail < Tool
  prepend Tool::AsksEverySend
  include Tool::Attaching
  include Tool::SendsMailOnce


  description "Send an email from your own address. To reply to an email you were sent, pass its message id as in_reply_to " \
    "and keep its subject with Re: in front, so it stays in the same thread. Mail on a subject you already have a thread about with " \
    "them is refused without in_reply_to, unless you pass new_thread: true. Mail may wait for the person's approval."
  ADDRESSES = { items: { type: "string", pattern: "^[^@\\s<>,]+@[^@\\s<>,]+$", maxLength: 254 }, max_items: 10 }.freeze
  argument :to, :array, **ADDRESSES, min_items: 1
  argument :cc, :array, **ADDRESSES, required: false, description: "Addresses to copy, shown to every recipient."
  argument :bcc, :array, **ADDRESSES, required: false, description: "Addresses to copy unseen by the other recipients."
  argument :subject, :string, min_length: 1, max_length: 200
  argument :body, :string, min_length: 1, max_length: 64_000,
    description: "#{DurableAssistants::EmailBody::DESCRIPTION} When format is markdown, write Markdown instead."
  argument :format, :string, required: false, enum: %w[ markdown ],
    description: "Leave out for plain text. Use markdown for bold, lists, links and simple tables in the HTML alternative."
  argument :in_reply_to, :string, required: false, max_length: 998, pattern: "^[^<>\\s]+$",
    description: "The message id of the email this answers, as it was given to you."
  argument :new_thread, :boolean, required: false,
    description: "True only when this starts a new conversation, though you have a thread with them on this subject."
  argument :from, :string, required: false, max_length: 254,
    description: "Which of your own addresses it goes from, where you have more than one. Left out, your usual one."
  argument :attachments, :array, required: false, items: { type: "string", minLength: 1, maxLength: 1_024 }, max_items: 10, unique_items: true,
    description: "Paths of files on your computer to attach, up to 10."
  reads_files :attachments, each: -> { Tool::Attaching.limits[:each] }, total: -> { Tool::Attaching.limits[:total] }
  asks :approval
  always_with_recipients
  reaches_others
  effect :external

  # The arguments are the whole of what the model chooses: the schema refuses
  # any other (Tool.schema). Its own Cc and Bcc are recipients like To, asked
  # about and held alike; the owner's forced Bcc is added by AgentMailer, out
  # of its sight.
  def permitted? = agent.sends_email?

  # Every address it goes to, Cc and Bcc too: an Always for one recipient
  # never lets another ride along unseen.
  def recipients = arguments.values_at("to", "cc", "bcc").flatten.compact.map { it.strip.downcase }.uniq

  # A reply to a member who mailed it, in their thread and to them alone,
  # goes unasked (Conversation#member_reply?), as its answer back does; so
  # does a self-serve owner's own turn's first mail to her alone (#to_self_serve_owner?).
  # An agent set to ask before email that leaves the team asks about mail to anyone outside its workspace's members, even where
  # the install approves everything or someone said Always to every email.
  # An Always for each outside recipient lets it go by the usual rules
  # (Agent#allows?), and its card offers only that Always.
  def leaves_team? = agent.asks_external_email? && ungranted_outside_recipients.any?
  def always? = !leaves_team? && super
  def even_approving_everything? = leaves_team? || super

  def approval_note(_arguments)
    "#{agent} is set to ask before email that leaves the team, so this asks." if leaves_team?
  end

  def asks = to_self_serve_owner? || conversation.member_reply?("Email", recipients, in_reply_to: arguments["in_reply_to"]) ? nil : super

  # The card shows the message with its files' names and sizes, and the
  # approval binds their bytes (Invocation#changed_since_approved?).
  def previews? = attached_paths.any?

  def preview
    found = attached_files
    return { "error" => "#{missing(found)} didn't arrive from the computer. Ask the agent to send again." } if missing(found)
    { **arguments.slice("from", "to", "cc", "bcc", "format"), "subject" => arguments["subject"], "attachments" => attachments_shown(found),
      "body" => arguments["body"], "digest" => attachments_digest(found) }
  end

  # Her own alarm's or routine's turn wakes her alone (Submission#woken_by_own_schedule?): mail from it to an address of her
  # own would only wait on her owner's card or come back to her, so it is refused before anyone is asked.
  TO_ITSELF_IN_ITS_OWN_TURN = "Alarm turns don't email yourself; answer in one line".freeze

  # A body whose first non-blank line is a shell error (e.g. a failed command substituted as the body) is refused before sending.
  SHELL_ERROR = /\A[a-z0-9_.\/-]+: (?:(?:\d+|line \d+): )?(?:(?:can't|cannot) open\b|[^\n]*(?i:No such file or directory|command not found))/

  # A reply sent as a new email, out of its thread: refused before anyone is
  # asked (Invocation#begin_work).
  def refusal
    return unknown_sender if unknown_sender
    return unsendable_body if unsendable_body
    return TO_ITSELF_IN_ITS_OWN_TURN if to_itself_in_its_own_turn?
    return if arguments["in_reply_to"] || arguments["new_thread"]
    earlier = Tool::SendEmail::EarlierMail.new(agent, arguments).message_id or return
    "Nothing was sent: you have a thread with them on this subject. Reply in it by passing in_reply_to #{earlier}, " \
      "or, if this really starts a new conversation, send again with new_thread: true."
  end

  def call(to:, subject:, body:, cc: [], bcc: [], in_reply_to: nil, new_thread: false, from: nil, attachments: [], format: nil)
    refuse_unsendable
    found = attached_files
    raise Tool::Refusal, "#{missing(found)} didn't arrive from your computer, so nothing was sent. Send again." if missing(found)
    send_once(to: to, sender: sender, domain: sender.split("@").last, tool_name: self.class.tool_name, recipients: recipients,
      parts: [ to, cc, bcc, subject, body, in_reply_to, attachments_digest(found) ]) do |message_id|
      deliver(found, message_id: message_id)
      { sent: to, messageId: message_id, attached: (found.map(&:name) if found.any?) }.compact
    end
  end

  # A self-serve owner's card: who sends it, and that nothing goes before she answers (Invocation#begin_work waits on
  # her), in place of the description; without the raw message id it answers.
  def what_it_does
    "#{agent.name} sends this from her own address. Nothing goes until you answer." if agent.workspace.self_serve?
  end

  def details(arguments)
    arguments.except("in_reply_to", Tool::NOTE) if agent.workspace.self_serve? && !previews?
  end

  def self.dispatch_words(arguments)
    Dispatch::Words.new(noun: "email", to: Array(arguments["to"]).to_sentence, excerpt: arguments["subject"].to_s,
      provider: "the Sent folder of the account it went from", log: "the Sent folder for its Message-ID, or ask the recipient")
  end

  private
    def attaching_arguments = arguments

    # The address it goes from: the one it named, or its own account's where
    # it can send through it, else its address here, as before.
    def sender = arguments["from"]&.strip&.downcase || (agent.mail_account.address if agent.own_mail?) || agent.email_address

    # The rule for mail to a self-serve owner: in a turn her own message or a reminder she set started
    # (Conversation#owners_turn), the run's first mail, to her current sign-in address alone,
    # the same but for case. Mail her assistant starts on its own, a second one, its own address,
    # her+x@, a look-alike or an address she has left, asks.
    def ungranted_outside_recipients
      granted = agent.permissions.where(tool_name: permission_name).pluck(:recipient)
      recipients.reject { granted.include?(it) || agent.workspace.member_contact?(it) }
    end

    def to_self_serve_owner?
      return false unless agent.workspace.self_serve? && recipients == [ agent.workspace.owner&.email.to_s.downcase ]
      turn = conversation.owners_turn(before: invocation.created_at || Time.current) or return false
      conversation.invocations.where(tool_name: self.class.tool_name, created_at: turn.created_at..).order(:id).first == invocation
    end

    def to_itself_in_its_own_turn?
      own = [ agent.email_address, *agent.mail_accounts.pluck(:address) ].compact.map(&:downcase)
      recipients.intersect?(own) && conversation.submissions.where(created_at: ..invocation.created_at).order(:id).last&.woken_by_own_schedule?
    end

    def unknown_sender
      return if arguments["from"].nil? || agent.sending_addresses.include?(sender)
      "Nothing was sent: #{sender} is not an address you send from. You send from #{agent.sending_addresses.to_sentence}."
    end

    def unsendable_body
      body = arguments["body"].to_s
      if body.blank?
        "Nothing was sent: the email body is blank. Write the message body and send again."
      elsif body.lstrip.match?(SHELL_ERROR)
        "Nothing was sent: the email body starts with a shell error instead of a message. Rewrite the body and send again."
      end
    end

    def deliver(found, message_id: nil)
      AgentMailer.message_from(agent, to: arguments["to"], cc: arguments["cc"].to_a, bcc: arguments["bcc"].to_a, subject: arguments["subject"], body: arguments["body"],
        in_reply_to: arguments["in_reply_to"], files: found.map { [ it.name, it.file.download ] }, message_id: message_id, from: sender,
        body_format: arguments["format"]).deliver_now
        .tap { invocation.uploads.destroy_all }
    rescue MailServer::NothingSent
      raise Tool::Refusal, NOT_REACHED
    rescue *Tool::SendsMailOnce::MAY_HAVE_GONE => problem
      raise Unanswered, problem.class.name
    rescue Net::SMTPFatalError => error
      raise Tool::Refusal, smtp_refusal(error)
    rescue Agent::MailAccount::SignInError => error
      cannot_sign_in(error)
    rescue Agent::MailAccount::ReadOnly => error
      refused(error)
    end

    # Mail leaves only through the agent's own sending account; never one it
    # only reads, nor, where that account is its only address, its address
    # here: checked before anything is held or sent, and again in AgentMailer.
    def refuse_unsendable
      raise Tool::Refusal, unknown_sender if unknown_sender
      raise Tool::Refusal, unsendable_body if unsendable_body
      account = agent.mail_account
      account&.refuse_sending!
      account&.refuse_unusable!
    rescue Agent::MailAccount::SignInError => error
      cannot_sign_in(error)
    rescue Agent::MailAccount::ReadOnly => error
      refused(error)
    end

    def cannot_sign_in(error)
      raise Tool::Refusal, "Your mail account couldn't sign in, so nothing was sent: #{error.message}"
    end

    def refused(error)
      raise Tool::Refusal, "#{error.message.delete_suffix(".")}, so nothing was sent."
    end
end
