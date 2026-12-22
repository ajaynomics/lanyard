require "test_helper"

# On a busy host a disk stall can keep the queue database's write lock for
# longer than Rails' usual 5 s wait, and Solid Queue's dispatcher or worker
# then dies with "database is locked". The queue database waits longer; the
# primary does not, because a waiting request holds one of a Falcon process's
# few connections.
class QueueDatabaseTest < ActiveSupport::TestCase
  # Fixture transactions would open one on the queue connection too, and hold
  # the very lock this test is about.
  self.use_transactional_tests = false

  setup do
    @path = Rails.root.join("tmp/queue-wait-test-#{Process.pid}.sqlite3").to_s
    @queue = production_config("queue", database: @path)
    ActiveRecord::Migration.suppress_messages do
      ActiveRecord::Tasks::DatabaseTasks.with_temporary_connection(@queue) { load Rails.root.join("db/queue_schema.rb") }
    end
    SolidQueue::Record.establish_connection(@queue)
  end

  teardown do
    SolidQueue::Record.remove_connection
    FileUtils.rm_f(Dir["#{@path}*"])
  end

  test "the dispatcher waits out a write lock held longer than 5 s" do
    held, release = Thread::Queue.new, Thread::Queue.new
    holder = Thread.new do
      SQLite3::Database.new(@path) do |db|
        db.execute("BEGIN IMMEDIATE")
        held << true
        release.pop
        db.execute("COMMIT")
      end
    end
    held.pop

    raw = SolidQueue::Record.connection.raw_connection
    clock, stage = 100.0, :waiting
    real_clock = Process.method(:clock_gettime)
    Process.define_singleton_method(:clock_gettime) do |clock_id, *args|
      next real_clock.call(clock_id, *args) unless clock_id == Process::CLOCK_MONOTONIC && args.empty?
      if stage == :waiting && raw.instance_variable_defined?(:@timeout_deadline)
        clock += 7.0
        stage = :advanced
      elsif stage == :advanced
        stage = :released
        release << true
      end
      clock
    end

    started = clock
    assert_nothing_raised { SolidQueue::ScheduledExecution.dispatch_next_batch(500) }
    assert_operator clock - started, :>, 6, "the lock was not held"
  ensure
    Process.define_singleton_method(:clock_gettime, real_clock) if real_clock
    release&.push(true)
    holder&.join
  end

  private
    def production_config(name, **overrides)
      config = ActiveRecord::Base.configurations.configs_for(env_name: "production", name: name)
      ActiveRecord::DatabaseConfigurations::HashConfig.new("test", name, config.configuration_hash.merge(overrides))
    end
end
