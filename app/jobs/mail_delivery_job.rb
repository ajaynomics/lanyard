# Action Mailer's own delivery job, with its arguments kept out of the log:
# they are what the mail says (ApplicationMailer.delivery_job).
class MailDeliveryJob < ActionMailer::MailDeliveryJob
  self.log_arguments = false

  # A workspace's own mail server whose saved sign-in can't be read now (the
  # vault down) is tried again, so a notice still arrives (AgentMailer#needs_you).
  retry_on Workspace::MailDomain::SignInError, wait: 5.minutes, attempts: 12
  # A server slow to answer is tried again; the last try raises (GlitchTip 2484).
  # Her answer back is never handed over twice: AnswerDeliveryJob.
  retry_on Net::OpenTimeout, Net::ReadTimeout, wait: :polynomially_longer, attempts: 5

  # The job's id goes to the mailer as its Message-ID (ApplicationMailer), so a
  # retry after the server took the mail is the same mail, not a second one.
  def perform(*, params: nil, **)
    super(*, params: { **params.to_h, delivery_job_id: job_id }, **)
  end
end
