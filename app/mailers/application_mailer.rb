require "net/smtp"

class ApplicationMailer < ActionMailer::Base
  default from: -> { DurableAssistants.config(:app, :mailer_from) }
  layout "mailer"
  # deliver_later queues a mail's own arguments (a card's title, a message);
  # this job keeps them out of the log.
  self.delivery_job = MailDeliveryJob

  # A Message-ID at the install's mail domain (config/mail.yml), not the host the
  # app runs on, which Mail would name; one a mailer chose (AgentMailer) stays.
  # A queued mail's is its job's id (MailDeliveryJob), the same on every try.
  after_action do
    domain = DurableAssistants::Email.domain
    headers["Message-ID"] = "<#{params[:delivery_job_id] || Mail.random_tag}@#{domain}>" if domain.present? && message.message_id.blank?
  end

  # An agent with no address yet (Agent#email_address: a self-serve sign-up stopped before its person's handle) writes
  # from the install's own: the one fallback for every mailer that sends as an agent.
  after_action { message.from = DurableAssistants.config(:app, :mailer_from) if message.from.blank? }

  # Mail goes out only through the install's SMTP server (config/mail.yml).
  def self.delivers? = DurableAssistants.config(:mail, :smtp_address).present?

  def self.deliver_mail(mail)
    super
  rescue Net::OpenTimeout
    raise Net::OpenTimeout, "SMTP server timed out opening the connection.", cause: nil
  end

  # TLS that fails while the connection opens: nothing was sent. An IOError,
  # as a dropped connection is, so what rides out one rides out this.
  class NotOpened < IOError; end

  # What fails while the session opens (Net::SMTP#do_start: connecting, TLS,
  # the greeting, signing in) sent nothing. Once it is open, a timeout or
  # broken TLS may come after the message was on its way, so each stays itself
  # (Tool::SendsMailOnce::MAY_HAVE_GONE).
  module Opening
    private def do_start(...)
      super
    rescue Errno::ETIMEDOUT
      raise Net::OpenTimeout, "SMTP server timed out opening the connection.", cause: nil
    rescue OpenSSL::SSL::SSLError
      raise NotOpened, "SMTP server's TLS failed opening the connection, so nothing was sent.", cause: nil
    end
  end
  Net::SMTP.prepend Opening
end
