# The code that confirms a person's mobile for approvals by text
# (ApprovalPhone), from the agent's own number. Built here, so the queue holds
# neither the number nor the code. A send voip.ms refused never went, so it is
# tried again while the person waits for the code, three times in all. One
# that may have gone (Voipms::Unconfirmed) is not: two codes would confuse.
class ApprovalPhoneCodeJob < ApplicationJob
  queue_as :default
  retry_on DurableAssistants::Voipms::Error, wait: :polynomially_longer, attempts: 3 do |_job, error|
    Rails.error.report(error, handled: true)
  end

  def perform(approval_phone)
    return if approval_phone.confirmed? || approval_phone.code.blank? || !approval_phone.agent.texts?

    approval_phone.agent.text(to: approval_phone.number, body: approval_phone.code_text)
  rescue DurableAssistants::Voipms::Unconfirmed => error
    Rails.error.report(error, handled: true)
  end
end
