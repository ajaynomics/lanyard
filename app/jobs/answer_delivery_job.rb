# Her answer back by email (AnswerBackMailer), held as any mail we know didn't go
# is (MailDeliveryJob). A server that took the message and went quiet
# (Net::ReadTimeout) may have delivered it, so it is never handed over again:
# the lost answer is reported, with its Message-ID, for a person to look for.
# It shows in GlitchTip, not on a card.
class AnswerDeliveryJob < MailDeliveryJob
  discard_on(Net::ReadTimeout) { |job, error| Rails.error.report(error, handled: true, context: { job_id: job.job_id }) }
end
