# A text to an agent's number, by voip.ms's id for it, with what the callback
# said of it (TextWebhooksController). Only voip.ms's own listing, read back by
# its id, can answer an approval text (ApprovalText::Reply): anyone holding the
# callback's token could write its words. Any other text is taken to the
# agent's thread as voip.ms listed it, marked read back; else with the
# callback's words (TextReceiveJob). Retried while
# voip.ms is slow to give it back; one it never gives back goes to the thread
# by the callback's words, or else is logged and its number's owner told
# (TextReceiveJob.lost). Any other failure to read it leaves the card on the web.
class ApprovalTextReplyJob < ApplicationJob
  queue_as :default
  self.log_arguments = false
  retry_on Net::OpenTimeout, Net::ReadTimeout, DurableAssistants::Voipms::TimedOut, wait: :polynomially_longer, attempts: 5 do |job, error|
    sms, sent = job.arguments
    sent&.dig(:body) ? TextReceiveJob.perform_later(sms, **sent) : TextReceiveJob.lost(sms, error, **sent.to_h)
  end

  def perform(sms, **sent)
    received = DurableAssistants::Voipms.received_text(sms)
    return if received && ApprovalText::Reply.new(id: sms.to_i, received: received).answer!
    return unless received || sent[:body]
    # Its words go on the queue only where the callback gave them already.
    TextReceiveJob.perform_later(sms, **(received && sent[:body] ? { **received.to_h, read_back: true } : sent))
  rescue DurableAssistants::Voipms::TimedOut
    raise
  rescue DurableAssistants::Voipms::Error => error
    Rails.error.report(error, handled: true)
    TextReceiveJob.perform_later(sms, **sent) if sent[:body]
  end
end
