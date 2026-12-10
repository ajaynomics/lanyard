# The first agent's hello to a new person (Agent::Welcome). Built here, so the queue
# holds neither their number nor the words. Never retried: a text that may
# have gone must not go twice.
class WelcomeJob < ApplicationJob
  queue_as :default

  # The hello's second text comes as its own job, a few seconds after the
  # first. `held:` is kept for jobs queued while the hello waited for the
  # sending hours: those still send its first text when they run.
  def perform(user, agent, second: false, held: false)
    welcome = Agent::Welcome.new(user, agent)
    if second then welcome.deliver_second
    elsif held then welcome.deliver_first
    else welcome.deliver
    end
  end
end
