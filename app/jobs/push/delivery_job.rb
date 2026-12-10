# One notice to each of the person's devices, out of the request or frame
# that caused it: a push service can be slow, and nothing should wait on it.
# Each device's failure is its own (Push::Subscription#deliver).
class Push::DeliveryJob < ApplicationJob
  # The notice's words (an agent's reply, a card's title) are not for the log.
  self.log_arguments = false
  discard_on ActiveJob::DeserializationError

  attr_writer :notice_scope

  # Keep the two original arguments readable by either worker version, and
  # keep the delivery scope out of payloads sent to devices.
  def serialize
    super.tap { it["notice_scope"] = @notice_scope if @notice_scope }
  end

  def deserialize(job_data)
    super
    @notice_scope = job_data["notice_scope"]
  end

  def perform(user, payload)
    if @notice_scope
      audience = Push::Audience.find(user.memberships, @notice_scope)
      return unless audience&.allows?(payload.fetch(:kind))
    end

    user.push_subscriptions.find_each { it.deliver(payload) } if Push.configured?
    user.push_devices.find_each { it.deliver(payload.symbolize_keys) } if Push.native?
  end
end
