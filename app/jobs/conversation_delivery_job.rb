# A channel's prepared turn can wait out a computer rebuild without keeping
# its receiver or a worker open. Retries carry the record, not the payload.
class ConversationDeliveryJob < ApplicationJob
  limits_concurrency key: ->(submission) { submission }
  retry_on Conversation::Submission::ComputerHeld, wait: :polynomially_longer, attempts: 10 do |job, error|
    submission = job.arguments.first
    Rails.error.report(error, handled: true, context: { submission_id: submission.id, conversation_id: submission.conversation_id })
    submission.computer_hold_expired
  end
  # A send the sidecar didn't answer, or couldn't be reached for (Conversation#submit): the same id is the same message.
  # Its tries spent, the turn ends and the thread says so, as the page did.
  retry_on DurableAssistants::PiDurable::Client::Error, wait: :polynomially_longer, attempts: 5 do |job|
    job.arguments.first.unreachable
  end
  discard_on ActiveJob::DeserializationError

  def perform(submission) = submission.deliver(wait_for_computer: true)
end
