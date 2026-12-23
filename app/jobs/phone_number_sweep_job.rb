# Every 10 minutes (config/recurring.yml), deliberately global: each self-serve
# agent still without a phone number, whose person is ready for one
# (Agent#ready_for_number?), is asked for one again (PhoneNumberOrderJob),
# so one that waited at the cap, or found no number, gets one once it can, with no
# console. The job orders at most one number per agent and stops at the cap
# (PhoneNumberOrder.for).
class PhoneNumberSweepJob < ApplicationJob
  def perform
    return unless PhoneNumberOrder.on? && !DurableAssistants::Telnyx.only?

    Agent.waiting_for_number.find_each { PhoneNumberOrderJob.perform_later(it, nil) if it.ready_for_number? } # tenancy-ok: the clock reads every self-serve agent
  end
end
