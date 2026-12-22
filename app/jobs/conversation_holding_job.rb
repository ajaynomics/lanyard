# Brings what a paused agent's thread holds up to date (Conversation::Holding).
# Paused or resumed, it first takes back what waits in the sidecar from before
# the resume; resumed, it then sends what was held, in order, and only then
# lets the agent stop holding. A message the sidecar refuses for good is set
# aside; a transient sidecar error is tried again a minute on while the pause
# or resume stays and running it again is safe, while any other error fails
# into Solid Queue. One at a time per thread, and the one job of a resume: what
# comes meanwhile adds none. Each message goes under its own id, so a send
# whose answer was lost is never read twice. The first try that fails is
# reported; a refusal for good to give back what waits
# (Conversation::Holding::PullBackRefused) is said and reported, never tried
# again, and what is held still goes: Rails holds only what
# the sidecar never took or gave back, so nothing goes twice, and a resume is
# never stranded resuming. A refused token (401, 403) is the
# app's state, so it is tried again, but AUTH_ATTEMPTS times only: then it fails into Solid Queue, the agent still resuming and what
# it holds kept.
class ConversationHoldingJob < ApplicationJob
  AUTH_REFUSALS = [ 401, 403 ].freeze
  AUTH_ATTEMPTS = 10

  class AuthRefused < StandardError
    attr_reader :status

    def initialize(error)
      @status = error.status
      super("The sidecar refused the app's token (HTTP #{status})")
    end
  end

  limits_concurrency key: ->(conversation) { conversation }
  retry_on DurableAssistants::PiDurable::Client::Error, wait: 1.minute, jitter: 0, attempts: :unlimited
  retry_on AuthRefused, wait: 1.minute, jitter: 0, attempts: AUTH_ATTEMPTS
  discard_on ActiveJob::DeserializationError

  def perform(conversation)
    begin
      conversation.hold_queued
    rescue Conversation::Holding::PullBackRefused => refused
      Rails.error.report(refused, handled: true, context: { conversation_id: conversation.id })
    end
    conversation.deliver_held(pull_back_refused: refused.present?)
  rescue DurableAssistants::PiDurable::Client::Error => error
    Rails.error.report(error, handled: true, context: { conversation_id: conversation.id }) if executions == 1
    raise AuthRefused, error if error.status.in?(AUTH_REFUSALS)
    raise
  end
end
