# Every EVERY (config/recurring.yml), deliberately global: jobs that failed
# since the last look go to the error tracker as one report, by class and
# count, so a new failure is seen the day it happens rather than found in a
# pile of hundreds. Only class names and counts: a failure's message may
# carry a person's words.
class FailedJobsAlertJob < ApplicationJob
  class NewFailures < StandardError; end

  EVERY = 10.minutes
  # A minute more than the schedule, so a look that starts late misses
  # nothing; a failure on the edge may be counted twice.
  LOOK_BACK = EVERY + 1.minute

  def perform
    failed = SolidQueue::FailedExecution.joins(:job).where(created_at: LOOK_BACK.ago..).group("solid_queue_jobs.class_name").count
    return if failed.empty?

    Rails.logger.error "Jobs failed since the last look: #{failed.to_json}"
    Rails.error.report NewFailures.new("Jobs failed since the last look"), handled: true, severity: :error,
      context: { count: failed.values.sum, failed: failed }
  end
end
