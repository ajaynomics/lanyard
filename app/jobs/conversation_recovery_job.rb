# Every minute (config/recurring.yml), deliberately global: asks the sidecar where each conversation whose run
# goes, or may, stands (Conversation#refresh_status!): a final frame that never arrived settles, a run Rails
# can't vouch for is found out, and a run that stalled is ended (Conversation#recover). A wait the sidecar
# still holds for a call already answered here is rung, and logged, so the sidecar settles it; until it has,
# the run is unknown, never working (Conversation::AnsweredWaits). A card alone is not a
# run: one waiting after the run ended needs no sidecar. An outside call
# whose run ended mid-call is settled as lost, and logged (Invocation.settle_abandoned), and a
# card nobody answered by its time ends (Invocation.settle_expired). A background helper whose end report
# never came is settled as failed, and logged, once the sidecar no longer runs it or it has been quiet too
# long (Helper.settle_lost), and one that ended and was never handed in goes in (HelperDeliveryJob.sweep).
# A send its agent's server never took, as during a restart, goes again under its
# own request id, which the sidecar admits once (Conversation::Submission.left_behind); never a call's.
# So does one saved but never stamped, its process ended before it went; not one kept back on purpose.
# One taken whose process ended before it was acknowledged is acknowledged, never sent again (.unacknowledged).
# One meant for a thread it can't go to (a mismatch) is reported once and given up, said under itself.
# Past the hour, or at once on a permanent refusal, it is not sent late: it is marked failed and its owner told so, once (.given_up).
class ConversationRecoveryJob < ApplicationJob
  def perform
    # `status` too: during a deploy, code from before execution_status starts runs it records only there.
    Conversation.where(execution_status: %w[ running unknown ]).or(Conversation.where(status: "running")).find_each do |conversation| # tenancy-ok: the recurring sweep covers every running conversation
      PollingOutage.new("conversation_recovery/#{conversation.id}").ride_out([ DurableAssistants::PiDurable::Client::Error ]) do
        conversation.refresh_status!
      end
    rescue Conversation::Mismatch => problem
      Rails.error.report(problem, handled: true, context: { conversation_id: conversation.id })
    end
    # A run its computer stopped before it was tried again (Conversation::ComputerRetry), in the last day.
    Conversation.where(execution_status: "error", failure: "computer_unavailable", computer_retries: 0, updated_at: 1.day.ago..).find_each do |conversation| # tenancy-ok: the recurring sweep covers every stopped conversation
      PollingOutage.new("conversation_recovery_computer/#{conversation.id}").ride_out([ DurableAssistants::PiDurable::Client::Error ]) do
        conversation.refresh_status!
      end
    rescue Conversation::Mismatch => problem
      Rails.error.report(problem, handled: true, context: { conversation_id: conversation.id })
    end
    Conversation::Submission.left_behind.find_each do |submission| # tenancy-ok: the recurring sweep sends every thread's own sends again
      next if submission.phone? || submission.kept_back?
      PollingOutage.new("conversation_recovery_submission/#{submission.id}").ride_out([ DurableAssistants::PiDurable::Client::Error ]) do
        submission.deliver(wait_for_computer: true)
      end
    rescue Conversation::Submission::Conflict => conflict
      Rails.error.report(conflict, handled: false, severity: :error, context: { conversation_id: submission.conversation_id, submission_id: submission.id })
      submission.conflicted
    rescue Conversation::ImagesRefused, Conversation::Submission::TooLarge
      submission.give_up
    rescue Conversation::Mismatch => problem
      Rails.error.report(problem, handled: true, context: { conversation_id: submission.conversation_id, submission_id: submission.id })
      submission.mismatched
    rescue Conversation::Submission::Refused
      next # temporarily refused; the next minute asks again, within RESEND_FOR
    end
    Conversation::Submission.unacknowledged.find_each(&:acknowledge!) # tenancy-ok: the recurring sweep finishes each thread's own taken sends
    Conversation::Submission.given_up.find_each { it.give_up unless it.kept_back? } # tenancy-ok: the recurring sweep tells each thread's own sends as failed
    Invocation.settle_abandoned
    Invocation.settle_expired
    HelperDeliveryJob.sweep
    Helper.settle_lost
  end
end
