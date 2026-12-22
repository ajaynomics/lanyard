class ConversationSyncJob < ApplicationJob
  # Pings arrive in bursts while a run streams; pulls of one conversation
  # run one at a time, and each pulls everything committed so far.
  limits_concurrency key: ->(conversation, **) { conversation }
  retry_on DurableAssistants::PiDurable::Client::Error, wait: 2.seconds, attempts: 3

  # A sidecar not there, as for a moment while a deploy swaps it, rides out: the next ping or page load pulls what
  # this missed, and one still gone five minutes on is reported (PollingOutage). Any other error keeps its tries.
  def perform(conversation, refresh: false)
    return conversation.sync_quietly if refresh

    conversation.sync_outage.ride_out([ DurableAssistants::PiDurable::Client::Unavailable ]) do
      conversation.sync!
      conversation.clear_live unless conversation.live_reply?
    end
  end
end
