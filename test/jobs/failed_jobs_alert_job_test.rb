require "test_helper"

# Against a real Solid Queue database: a job that failed since the last look
# is reported to the error tracker, by class and count, and an old failure is
# never reported again.
class FailedJobsAlertJobTest < ActiveSupport::TestCase
  # Built before the test's transaction opens, so its tables are committed;
  # what each test writes to it is rolled back with the rest.
  def before_setup
    @path = Rails.root.join("tmp/failed-jobs-alert-job-test-#{Process.pid}.sqlite3").to_s
    queue = ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "queue", adapter: "sqlite3", database: @path)
    ActiveRecord::Migration.suppress_messages do
      ActiveRecord::Tasks::DatabaseTasks.with_temporary_connection(queue) { load Rails.root.join("db/queue_schema.rb") }
    end
    SolidQueue::Record.establish_connection(queue)
    super
  end

  def after_teardown
    super
    SolidQueue::Record.remove_connection
    FileUtils.rm_f(Dir["#{@path}*"])
  end

  test "jobs that failed since the last look are reported by class and count, without their messages" do
    fail_job "EmailFetchJob", at: 3.minutes.ago
    fail_job "EmailFetchJob", at: 1.minute.ago
    fail_job "RoutineJob", at: 2.minutes.ago

    log = StringIO.new
    report = with_logger(ActiveSupport::Logger.new(log)) do
      assert_error_reported(FailedJobsAlertJob::NewFailures) { FailedJobsAlertJob.perform_now }
    end

    assert_equal "Jobs failed since the last look", report.error.message, "one message, so the tracker keeps them as one issue"
    assert_equal 3, report.context[:count]
    assert_equal({ "EmailFetchJob" => 2, "RoutineJob" => 1 }, report.context[:failed])
    assert_includes log.string, %(Jobs failed since the last look: {"EmailFetchJob":2,"RoutineJob":1}), "logged too, for an install without a tracker"
    assert_no_match(/made-up secret/, report.inspect + log.string)
  end

  test "a failure from before the last look is not reported again" do
    fail_job "EmailFetchJob", at: FailedJobsAlertJob::LOOK_BACK + 1.minute

    assert_no_error_reported { FailedJobsAlertJob.perform_now }
  end

  test "nothing is reported when nothing failed" do
    assert_no_error_reported { FailedJobsAlertJob.perform_now }
  end

  test "it runs on the recurring schedule, once a look" do
    schedule = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true).dig("production", "failed_jobs_alert")

    assert_equal "FailedJobsAlertJob", schedule["class"]
    assert_equal "every #{FailedJobsAlertJob::EVERY.in_minutes.to_i} minutes", schedule["schedule"]
  end

  private
    def with_logger(logger)
      previous, Rails.logger = Rails.logger, logger
      yield
    ensure
      Rails.logger = previous
    end

    def fail_job(class_name, at:)
      at = at.ago if at.is_a?(ActiveSupport::Duration)
      job = SolidQueue::Job.create!(class_name: class_name, queue_name: "default", arguments: {})
      SolidQueue::FailedExecution.create!(job: job, created_at: at,
        error: { exception_class: "RuntimeError", message: "made-up secret in a message", backtrace: [] })
    end
end
