# Forgets a deleted agent's conversations in the sidecar (agent/forget.mjs):
# their work stops now, and every row of them goes at its next start, helpers
# included. The agent is gone by now: its owner and its ids say what to forget.
class ConversationForgetJob < ApplicationJob
  retry_on DurableAssistants::PiDurable::Client::Error, wait: :polynomially_longer, attempts: 10

  def perform(owner_id, agent_id, durable_ids)
    access = Agent::Access.for(Agent.new(id: agent_id, user_id: owner_id))
    client = DurableAssistants::PiDurable::Client.new
    durable_ids.each do |id|
      client.forget(access, id)
    rescue DurableAssistants::PiDurable::Client::Error => error
      raise unless error.status == 404 # the sidecar never knew it, or has deleted it already
    end
  end
end
