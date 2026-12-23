# Starts a new agent's boxd machine as soon as the agent exists (Agent#enqueue_setup_jobs), so its
# first message need not wait minutes for a first boot. Its thread is admitted first: the sidecar
# wakes only a conversation it knows, and names the machine after it. Tried once. A start that fails
# is logged and dropped, and the first message starts the machine as it always has, in the same thread
# and so on the same machine; one sent while this start is under way waits on it (agent/runtime.mjs,
# wakeComputer).
class ComputerPrewarmJob < ApplicationJob
  discard_on ActiveJob::DeserializationError
  discard_on DurableAssistants::PiDurable::Client::Error, Conversation::Mismatch do |job, error|
    why = [ error.class.name, error.try(:status), error.try(:category) ].compact.join(" ")
    Rails.logger.warn "Computer prewarm for agent #{job.arguments.first.id} failed (#{why}); its first message starts the computer"
  end

  def perform(agent)
    return unless agent.prewarm_computer? && (descriptor = agent.computer.descriptor)

    conversation = agent.conversation
    conversation.admit!
    DurableAssistants::PiDurable::Client.new.wake_computer(conversation.access, conversation.durable_id, computer: descriptor)
  end
end
