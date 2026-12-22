# Every day (config/recurring.yml), deliberately global: a deleted agent's placed calls, kept
# OutboundCall::KEPT_AFTER_AGENT after it went, go for good, transcript and audio. A live agent's never.
class OutboundCallPurgeJob < ApplicationJob
  def perform
    OutboundCall.due_for_purge.find_each(&:destroy) # tenancy-ok: the purge clears every deleted agent's old calls
  end
end
