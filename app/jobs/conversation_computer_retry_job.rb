# Runs a thread again once its computer has had a moment to start
# (Conversation::ComputerRetry). One that can't reach the sidecar is left to
# the minute's sweep, which finds the run still stopped and tries again.
class ConversationComputerRetryJob < ApplicationJob
  limits_concurrency key: ->(conversation) { conversation }
  discard_on ActiveJob::DeserializationError

  def perform(conversation) = conversation.retry_computer
end
