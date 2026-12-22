# Hands in the answer of a helper that ended and couldn't be handed in then (Helper#hand_in), asked every minute
# (HelperDeliveryJob.sweep, from ConversationRecoveryJob) until it is, as WorkflowSweepJob does for a workflow's run.
class HelperDeliveryJob < ApplicationJob
  limits_concurrency key: ->(helper) { helper }, duration: 5.minutes, on_conflict: :discard
  discard_on ActiveJob::DeserializationError

  def self.sweep = Helper.undelivered.find_each { perform_later(it) } # tenancy-ok: the recurring sweep covers every conversation

  def perform(helper) = helper.hand_in
end
