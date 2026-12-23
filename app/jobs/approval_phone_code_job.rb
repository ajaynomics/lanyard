# The code that confirms a person's mobile for approvals by text
# (ApprovalPhone), from the agent's own number. Built here, so the queue holds
# neither the number nor the code. A send voip.ms refused never went, so it is
# tried again while the person waits for the code, three times in all. One
# that may have gone (Voipms::Unconfirmed) is not: two codes would confuse.
# A refusal for the account's daily limit (Voipms::Error#exhausted?) can't
# succeed until tomorrow, so it is not tried again. After the last refusal the
# phone keeps when, so the code screen can say so; a later send that goes clears it.
class ApprovalPhoneCodeJob < ApplicationJob
  queue_as :default
  retry_on DurableAssistants::Carrier::Error, wait: :polynomially_longer, attempts: 3 do |job, error|
    job.not_sent(job.arguments.first, error)
  end

  def perform(approval_phone)
    return if approval_phone.confirmed? || approval_phone.code.blank? || !approval_phone.agent.texts_out?

    message_id = approval_phone.agent.text(to: approval_phone.number, body: approval_phone.code_text, because: :code)
    approval_phone.update!(code_send_failed_at: nil, code_message_id: message_id.to_s.presence)
    approval_phone.agent.conversation&.record_sent_text(approval_phone.code_text_masked, to: approval_phone.number,
      request_id: "approval-code:#{approval_phone.id}:#{job_id}")
  rescue DurableAssistants::Carrier::Error => error
    raise unless error.exhausted? || error.reason == :unregistered
    not_sent(approval_phone, error)
  rescue DurableAssistants::Carrier::Unconfirmed => error
    Rails.error.report(error, handled: true)
  end

  def not_sent(approval_phone, error)
    approval_phone.update!(code_send_failed_at: Time.current)
    Rails.error.report(error, handled: true)
  end
end
