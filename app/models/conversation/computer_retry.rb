# A run whose computer couldn't start (computer_unavailable), a new person's
# fresh Sprite say, is not left stopped with the message unanswered. The
# thread keeps working, and after each wait the sidecar runs it again on the
# thread as it stands, which answers that message once
# (ConversationComputerRetryJob). Only after the last is the stop said.
# A run that ends any other way gives the next stop its tries again.
module Conversation::ComputerRetry
  extend ActiveSupport::Concern

  WAITS = [ 30.seconds, 2.minutes, 5.minutes ].freeze
  # A try due this long ago and not yet made was lost (a job queue reset):
  # the next look counts it and waits again.
  LOST = 2.minutes

  # Whether a run that stopped for `reason` is to be tried again: then it is
  # due, at most once at a time, and the thread is still working.
  def retrying_computer?(reason)
    return false unless reason == "computer_unavailable" && !agent.paused?

    with_lock do
      next true if computer_retry_at && computer_retry_at > LOST.ago
      next false if computer_retries >= WAITS.size

      update!(computer_retries: computer_retries + 1, computer_retry_at: WAITS[computer_retries].from_now)
      ConversationComputerRetryJob.set(wait_until: computer_retry_at).perform_later(self)
      true
    end
  end

  def retry_computer
    return unless with_lock { computer_retry_at.present?.tap { update!(computer_retry_at: nil) } }

    client.continue_after_computer(access, durable_id)
    refresh_status!
  end

  # A run that ended any other way, or a new message taken, gives the next
  # stop its tries again; a try still due is dropped.
  def reset_computer_retries
    update!(computer_retries: 0, computer_retry_at: nil) if computer_retries.positive? || computer_retry_at
  end
end
