# The first agent's hello to a new person (Agent::Welcome). Built here, so the queue
# holds neither their number nor the words. Never retried: a text that may
# have gone must not go twice.
class WelcomeJob < ApplicationJob
  queue_as :default

  # `second:` and `offer:` jobs, queued before those texts were dropped, send nothing.
  def perform(user, agent, second: false, offer: false, held: false)
    return if second || offer
    welcome = Agent::Welcome.new(user, agent)
    held ? welcome.deliver_first : welcome.deliver
  end
end
