# Reads one agent's Concourse event log in the job role for a quarter of an
# hour (ConcourseAgent#listen), then enqueues itself again. One per agent: a
# second is discarded, so the minute's sweep may enqueue one whenever it likes
# and only a missing listener starts. An agent Concourse rings for
# (ConcourseAgent#pushed?) is read only when rung (ConcourseRingJob, which
# shares this lock), so no job holds a worker.
class ConcourseListenJob < ApplicationJob
  RECONNECT = 5.seconds # after the semaphore is released, so the next is not discarded
  AFTER_FAILURE = 30.seconds # as the Pi connector waits
  # Its agent or Concourse not answering, as while a deploy restarts it (PollingOutage).
  TRANSIENT = [
    ->(problem) { problem.is_a?(DurableAssistants::PiDurable::Client::Error) && problem.status == 503 },
    DurableAssistants::Concourse::Client::Error
  ].freeze

  limits_concurrency key: ->(concourse_agent) { concourse_agent }, duration: 20.minutes, on_conflict: :discard
  discard_on ActiveJob::DeserializationError # taken off Concourse meanwhile

  def perform(concourse_agent)
    wait = AFTER_FAILURE
    listened = PollingOutage.new("concourse_listen/#{concourse_agent.id}").ride_out(TRANSIENT) { concourse_agent.listen }
    wait = RECONNECT if listened
  ensure
    # One whose credentials fail stops here; the minute's sweep starts it again once they work.
    # One no longer rung, even after a ring, listens on as a listener, never queued behind one.
    again = concourse_agent.class.find_by(id: concourse_agent.id) # tenancy-ok: this record, still there
    ConcourseListenJob.set(wait: wait).perform_later(again) if again&.connected? && !again.pushed?
  end
end
