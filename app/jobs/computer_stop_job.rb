# Stops a computer's Sprites, one per conversation, their files kept: when its
# computer is turned off or switched away, or its conversation is archived
# Never deletes one; that is ComputerRemovalJob, for a deleted
# agent. A Sprite whose work still runs (409) is tried again later, and the
# failed job is reported (FailedJobsAlertJob) once its tries run out. Its agent
# crosses the queue as the record; one deleted before the job runs is
# dropped, since ComputerRemovalJob deletes its Sprites.
class ComputerStopJob < ApplicationJob
  retry_on DurableAssistants::PiDurable::Client::Error, wait: :polynomially_longer, attempts: 10
  discard_on ActiveJob::DeserializationError

  def perform(agent, computer, durable_ids, service: nil)
    access = Agent::Access.for(agent)
    client = DurableAssistants::PiDurable::Client.new
    durable_ids.each do |id|
      client.stop_computer(access, id, computer:, service:)
    rescue DurableAssistants::PiDurable::Client::Error => error
      raise unless error.status == 404 # the sidecar never knew this conversation
    end
  end
end
