# Concourse's ring (ConcoursePushesController): a read of the agent's event log
# as ConcourseListenJob reads it, under the same lock. A ring while a read holds
# it waits for that read to end, not discarded, since its event may have come
# after the read's last look; it then reads, and finds nothing if it was read.
class ConcourseRingJob < ConcourseListenJob
  limits_concurrency key: ->(concourse_agent) { concourse_agent }, group: "ConcourseListenJob", duration: 20.minutes
end
