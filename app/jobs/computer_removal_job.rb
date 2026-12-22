# Deletes a deleted agent's Sprites, one per conversation. A Sprite is made never
# to expire, so without this every deleted agent leaves its computers behind.
# The agent is gone by now: its owner and its ids say what to delete.
class ComputerRemovalJob < ApplicationJob
  retry_on DurableAssistants::PiDurable::Client::Error, wait: :polynomially_longer, attempts: 10

  # By the owner's id, so it runs even after an owner's row is gone; a removal enqueued before
  # names the owner's record. `platform` is "boxd" for a boxd machine; one
  # enqueued before it was said is a Sprite. `service` is a Sprite's named Sprites service (Computer#sidecar_target).
  # `forget`: the deleted agent's conversations are then forgotten (ConversationForgetJob), once its Sprites are gone.
  def perform(owner, agent_id, computer, durable_ids, platform = nil, service: nil, forget: false)
    owner_id = owner.is_a?(User) ? owner.id : owner
    access = Agent::Access.for(Agent.new(id: agent_id, user_id: owner_id))
    client = DurableAssistants::PiDurable::Client.new
    durable_ids.each do |id|
      client.remove_computer(access, id, computer:, platform:, service:)
    rescue DurableAssistants::PiDurable::Client::Error => error
      raise unless error.status == 404 # the sidecar never knew this conversation
    end
    ConversationForgetJob.perform_later(owner_id, agent_id, durable_ids) if forget
  end
end
