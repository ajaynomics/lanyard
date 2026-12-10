# A text to an agent's number that wasn't an answer to an approval text
# (ApprovalTextReplyJob), by voip.ms's id for it, with what the callback said
# of it: taken to the agent's thread, whoever sent it (Agent::IncomingText).
# One read back from voip.ms, here or by ApprovalTextReplyJob, says so.
# Retried while the agent's server can't take it; its id makes it one message.
# Retried too while voip.ms is slow to give back one whose words the callback
# left out; one it never gives back is logged, and its number's owner told (lost).
class TextReceiveJob < ApplicationJob
  queue_as :default
  self.log_arguments = false
  retry_on DurableAssistants::PiDurable::Client::Error, Conversation::Submission::Refused, wait: :polynomially_longer, attempts: 5
  retry_on Net::OpenTimeout, Net::ReadTimeout, DurableAssistants::Voipms::TimedOut, wait: :polynomially_longer, attempts: 5 do |job, error|
    lost(job.arguments.first, error, **job.arguments.second.to_h)
  end

  # The text as the callback said it, where it gave its words; else as voip.ms
  # lists it by its id, or nil when it lists none.
  def self.received(sms, from: nil, to: nil, body: nil, at: nil)
    return DurableAssistants::Voipms::Received.new(from:, to:, body:, at:) if body
    DurableAssistants::Voipms.received_text(sms)
  end

  # The owner of the agent whose number it went to is told, to ask the sender
  # to send it again. A callback that names neither (an older number's) leaves
  # only its id, and no one to tell.
  def self.lost(sms, error, from: nil, to: nil, **)
    Rails.logger.warn "Text #{sms} didn't come through from voip.ms after #{error.class} on every try; it is lost"
    Rails.error.report(error, handled: true, context: { sms: sms })
    agent = Agent.find_by(phone_number: to) if from && to # tenancy-ok: a number belongs to one agent install-wide
    return unless (owner = agent&.workspace&.owner)

    Push.deliver owner, kind: "texts", agent: agent, title: "#{agent.name} missed a text",
      body: "A text from #{from} didn't come through; ask them to resend.",
      url: Rails.application.routes.url_helpers.root_path, tag: "text-lost-#{sms}"
  end

  def perform(sms, read_back: false, **sent)
    received = self.class.received(sms, **sent) or return
    Agent::IncomingText.new(id: sms.to_i, received: received, read_back: read_back || sent[:body].nil?).deliver
  rescue DurableAssistants::Voipms::TimedOut
    raise
  rescue DurableAssistants::Voipms::Error => error
    Rails.error.report(error, handled: true)
  end
end
