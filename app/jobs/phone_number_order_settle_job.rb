# Settles an order whose buy timed out (PhoneNumberOrder#settle): asks voip.ms
# whether the account lists its number, every RETRY_WAIT, about a quarter of an
# hour in all, then gives up (PhoneNumberOrder#give_up). Never buys.
class PhoneNumberOrderSettleJob < ApplicationJob
  RETRY_WAIT = 3.minutes

  retry_on PhoneNumberOrder::NotSettled, DurableAssistants::Voipms::Error, wait: RETRY_WAIT, attempts: 6 do |job, error|
    job.arguments.first.give_up(error)
  end

  def perform(phone_number_order)
    phone_number_order.settle
  end
end
