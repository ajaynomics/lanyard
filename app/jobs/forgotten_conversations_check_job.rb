# Every day (config/recurring.yml), deliberately global: deleted agents'
# conversations are deleted only at the sidecar's next start (agent/forget.mjs). One waiting more than a week is said to the install's
# alert list (ALERTS__EMAILS), every day until it goes; one this can't read fails.
class ForgottenConversationsCheckJob < ApplicationJob
  WAIT = 7.days

  def perform
    forgotten = DurableAssistants::PiDurable::Client.new.forgotten
    since = forgotten["since"] && Time.iso8601(forgotten["since"])
    return unless since && since < WAIT.ago

    DurableAssistants.config(:alerts, :emails, default: []).each { AlertMailer.forgetting_waits(forgotten["waiting"].to_i, since, to: it).deliver_later }
  end
end
