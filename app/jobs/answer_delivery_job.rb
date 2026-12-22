# Her answer back by email (AnswerBackMailer), with its arguments kept out of
# the log, as MailDeliveryJob keeps a notice's. A server that never opened a
# connection took nothing, so it is tried again under the same Message-ID, its
# job's id (ApplicationMailer). One that took the message and went quiet
# (Net::ReadTimeout) may have delivered it, so it is never handed over again:
# the lost answer is reported, with its Message-ID, for a person to look for.
# It shows in GlitchTip, not on a card.
class AnswerDeliveryJob < ActionMailer::MailDeliveryJob
  self.log_arguments = false

  # A workspace's own mail server whose saved sign-in can't be read now sent nothing.
  retry_on Workspace::MailDomain::SignInError, wait: 5.minutes, attempts: 12
  retry_on Net::OpenTimeout, wait: :polynomially_longer, attempts: 5
  discard_on(Net::ReadTimeout) { |job, error| Rails.error.report(error, handled: true, context: { job_id: job.job_id }) }

  def perform(*, params: nil, **)
    super(*, params: { **params.to_h, delivery_job_id: job_id }, **)
  end
end
