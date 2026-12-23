# Mail an agent sends, sent once (#86, docs/email.md "When the mail server
# doesn't answer"). Its Message-ID is chosen and recorded (Dispatch) before
# the message is handed over, so a server that takes it and never answers
# leaves a message that can be looked for: in the Sent folder of the account
# it went through, by that Message-ID alone, and nowhere else. Found, it
# went; not found yet, it is checked in the background; with no Sent folder
# to ask, it stays unknown until a person who checked says on its card
# whether it went (Dispatch#close). A retry meanwhile sends nothing, and
# nothing is ever called "not sent" for being missing from a Sent folder,
# which holds only what its server chose to file there.
#
# The includer sends inside #send_once, raising Unanswered where the server
# may have taken it. Whether there is a Sent folder to ask, and what it holds,
# is the same question for every one of them: its own account's, by that one
# Message-ID (#sent_folder?, .find_dispatched).
module Tool::SendsMailOnce
  extend ActiveSupport::Concern

  CHECKING = "Unknown: the mail server took it but didn't answer in time, and it can't be found in your Sent folder yet, so it may have gone. " \
    "Don't send it again: it is being checked, and you'll be told here whether it went. Tell your person it may not have arrived yet."
  UNCONFIRMABLE = "Unknown: the mail server didn't answer in time, and there is no Sent folder this app may read to check, so it may have gone. " \
    "Don't send it again. Tell your person, who can look for it by its Message-ID and say on its card whether it went."

  # The server may have taken the message: these come only once a connection
  # is open (ETIMEDOUT while opening is Net::OpenTimeout, ApplicationMailer),
  # and may come after the message was on its way. Anything else (refused,
  # unreachable, a 4xx or 5xx) sent nothing.
  MAY_HAVE_GONE = [ Net::ReadTimeout, Net::WriteTimeout, EOFError, Errno::ECONNRESET, Errno::EPIPE,
    Errno::ETIMEDOUT, OpenSSL::SSL::SSLError ].freeze

  NOT_REACHED = "The mail server couldn't be reached or didn't let us in, so nothing was sent. Tell your person it was not sent."

  # The server may have taken the message: it went quiet, or dropped the
  # connection, after the message was on its way.
  class Unanswered < StandardError; end

  class_methods do
    # Its message is mail, so a person looks for it by Message-ID in a Sent
    # folder (Dispatch#where_to_check).
    def dispatches_mail? = true

    # Whether its own account's Sent folder holds a message whose server never
    # answered (Dispatch#check): only the account it went through, and only
    # that message. Its Message-ID when it does, nil when not yet.
    def find_dispatched(dispatch)
      account = sent_through(dispatch) or raise Dispatch::LookupFailed, "no Sent folder may be read"
      dispatch.provider_id if account.sent?(dispatch.provider_id)
    rescue Agent::MailAccount::SentFolder::Unreadable => problem
      raise Dispatch::LookupFailed, problem.message
    end

    # The agent's own account it went through, its default or one named
    # (#630), if it still sends from it and its Sent folder can be read. Never
    # the install's shared mailbox: mail that went the install's way has no
    # Sent folder to ask.
    def sent_through(dispatch)
      account = dispatch.agent.mail_accounts.sending.find_by(address: dispatch.sender)
      account if account&.reads_sent?
    end
  end

  private
    def sent_folder?(dispatch) = self.class.sent_through(dispatch).present?
    def find_dispatched(dispatch) = self.class.find_dispatched(dispatch)

    # Yields the Message-ID to send under; the block's answer is the call's
    # once it went. `parts` are what make it the same message again.
    def send_once(to:, sender:, domain:, tool_name:, parts:, dispatch_recorder: nil, recipients: nil)
      fingerprint = Dispatch.fingerprint(tool_name, sender, *parts)
      refuse_repeated_mail(to, fingerprint)
      message_id = "#{SecureRandom.alphanumeric(24)}@#{domain}"
      attributes = { tool_name: tool_name, sender: sender, fingerprint: fingerprint, provider_id: message_id }
      dispatch = dispatch_recorder ? dispatch_recorder.call(**attributes) : Dispatch.record(invocation, **attributes, recipients: recipients)
      return if dispatch_recorder && !dispatch && !invocation.calling_outside?
      return mail_tried(invocation.reload_dispatch, to) unless dispatch
      begin
        answer = yield message_id
      rescue Unanswered
        return unanswered(dispatch, to)
      rescue StandardError
        dispatch.refused
        raise
      end
      dispatch.confirm(message_id)
      answer
    end

    def unanswered(dispatch, to)
      unless sent_folder?(dispatch)
        dispatch.unconfirmable
        return mail_tried(dispatch, to)
      end
      found = begin
        find_dispatched(dispatch)
      rescue Dispatch::LookupFailed => problem
        report_lookup_failed(dispatch, problem)
        nil
      end
      found ? dispatch.confirm(found) : dispatch.checking!
      mail_tried(dispatch, to)
    end

    # What the call answers for mail it tried, once its server never answered.
    def report_lookup_failed(dispatch, problem)
      # Pre-populate backtrace so ErrorReporter#ensure_backtrace does not re-raise and attach $! as cause.
      error = Dispatch::LookupFailed.new("Sent lookup failed (#{problem.class.name})")
      error.set_backtrace(caller_locations)
      Rails.error.report(error, handled: true, context: { dispatch_id: dispatch.id, agent_id: dispatch.agent.id })
    end

    def mail_tried(dispatch, to)
      raise Tool::Refusal, "This email to #{to.to_sentence} was not sent." if dispatch.not_sent?
      return { sent: to, messageId: dispatch.provider_id } if dispatch.sent?
      { unknown: to, messageId: dispatch.provider_id, note: dispatch.unknown? ? UNCONFIRMABLE : CHECKING }
    end

    # A permanent 5xx rejection from SMTP (e.g. 550 refused recipient): the
    # server turned the message away before accepting it, so nothing was sent.
    # Speaks in our own words with only the 3-digit status code, never echoing
    # raw server text (which may name a forced Bcc or carry untrusted words).
    def smtp_refusal(error, what: "nothing was sent")
      code = (error.respond_to?(:response) && error.response&.status.to_s[/\A5\d\d\z/]) || error.message.to_s[/\A(5\d\d)\b/, 1]
      detail = code ? " (SMTP #{code})" : ""
      if code.in?(%w[ 550 551 553 ])
        "The mail server refused the address#{detail}, so #{what}. Check the address and tell your person it was not sent."
      else
        "The mail server refused the message#{detail}, so #{what}. Tell your person it was not sent."
      end
    end

    # The same message again, just sent or perhaps sent: the agent retrying
    # mail that went, or may have, so it isn't sent twice.
    def refuse_repeated_mail(to, fingerprint)
      earlier = agent.dispatches.repeated(fingerprint, by: invocation) or return
      at = Conversation.stamp(earlier.created_at, agent.time_zone)
      id = "Message-ID <#{earlier.provider_id}>"
      raise Tool::Refusal, "This same email went to #{to.to_sentence} at #{at} (#{id}), so it wasn't sent again." if earlier.sent?
      raise Tool::Refusal, "This same email to #{to.to_sentence}, sent at #{at}, may have gone and whether it did is still unknown (#{id}), " \
        "so it wasn't sent again. Ask your person to check #{earlier.where_to_check} and say on its card whether it went." if earlier.unknown?
      raise Tool::Refusal, "This same email to #{to.to_sentence}, sent at #{at}, may have gone and is still being checked (#{id}), " \
        "so it wasn't sent again. You'll be told here whether it went."
    end
end
