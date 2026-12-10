# Orders a number for a new agent (PhoneNumberOrder), or, without one, the
# phone pool's next spare (PhoneNumberOrder.refill), one at a time across the
# install, so two orders never both pass the cap. An order is never retried:
# it cannot be undone. A spare whose buy timed out is tried again, which
# settles it once the account lists it rather than buying another.
class PhoneNumberOrderJob < ApplicationJob
  limits_concurrency to: 1, key: "phone_pool", duration: 5.minutes
  retry_on PhoneNumberOrder::NotSettled, wait: PhoneNumberOrder::SETTLE_WAIT, attempts: 6 do |_job, error|
    PhoneNumberOrder.unknown.where(agent: nil).each { it.give_up(error) } # tenancy-ok: the install's spares
  end

  def perform(agent, place)
    agent ? PhoneNumberOrder.for(agent, PhoneNumberOrder::Place.from_h(place)) : PhoneNumberOrder.refill
  end
end
