require "test_helper"

# The job role's one process only grows: Ruby seldom hands memory back, and at
# the container's cap the kernel kills it mid-job. Past its limit the process
# restarts itself, but never while a call an agent waits on or a phone call
# runs in it. Its size is read from a status file as /proc shows it; the
# claims it waits for are in a real Solid Queue database.
class MemoryWatchdogTest < ActiveSupport::TestCase
  # Built before the test's transaction opens, so its tables are committed;
  # what each test writes to it is rolled back with the rest.
  def before_setup
    @path = Rails.root.join("tmp/memory-watchdog-test-#{Process.pid}.sqlite3").to_s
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

  setup do
    @status = Tempfile.new("status")
    @restarts = []
    @log = StringIO.new
    @logger, Rails.logger = Rails.logger, ActiveSupport::Logger.new(@log).tap { it.level = :warn }
  end

  teardown do
    Rails.logger = @logger
    @status.close!
  end

  test "under its limit it does nothing" do
    grow_to 1_400
    assert_not watchdog.check
    assert_empty @restarts
  end

  test "over its limit with nothing to wait for, it says so in one line and restarts" do
    grow_to 1_600
    assert watchdog.check
    assert_equal 1, @restarts.size
    assert_equal 1, @log.string.lines.size
    assert_match(/1600 MB, over its 1500 MB/, @log.string)
  end

  test "it waits for a call an agent waits on, or a phone call, claimed in this process" do
    freeze_time
    grow_to 1_600
    dog = watchdog
    %w[ calls voice ].each do |queue|
      claim = claim(queue)
      assert_not dog.check, "restarted in the middle of a #{queue} job"
      claim.destroy!
    end
    assert_empty @log.string

    travel 2.minutes do
      assert dog.check
    end
    assert_match(/waiting 120 s/, @log.string)
  end

  test "a wait that ended when its size fell back under the limit is not counted again" do
    freeze_time
    grow_to 1_600
    dog = watchdog
    call = claim("calls")
    assert_not dog.check
    call.destroy!

    travel 1.minute
    grow_to 1_400
    assert_not dog.check

    travel 5.minutes
    grow_to 1_600
    assert dog.check
    assert_match(/waiting 0 s/, @log.string)
  end

  test "another queue's work, or a call claimed by another process, is not waited for" do
    grow_to 1_600
    claim("default")
    claim("calls", pid: Process.pid + 1)
    claim("calls", hostname: "another-host")

    assert watchdog.check
  end

  test "where there is no /proc it never restarts" do
    assert_not watchdog(status: "/nonexistent/status").check
    assert_empty @restarts
  end

  test "the limit is JOB_MEMORY_LIMIT_MB, 1500 unless set" do
    assert_equal 1_500, MemoryWatchdog.new.limit_mb
    with_env("JOB_MEMORY_LIMIT_MB" => "900") { assert_equal 900, MemoryWatchdog.new.limit_mb }
  end

  test "a process just started is left to load the app, then looked at every so often" do
    grow_to 1_600
    restarted = Concurrent::Event.new
    dog = MemoryWatchdog.new(status: @status.path, settle: 1, every: 0.05, restart: -> { restarted.set })

    dog.start
    assert_not restarted.wait(0.5), "looked at while the app was still loading"
    assert restarted.wait(5), "never looked once it had settled"
  ensure
    dog&.stop
  end

  test "an unexpected error in the watch loop reports to Rails.error before stopping" do
    dog = MemoryWatchdog.new(limit_mb: 1_500, status: @status.path, settle: 0, every: 0, restart: -> { @restarts << Time.current })
    dog.define_singleton_method(:check) { raise RuntimeError, "boom" }

    assert_error_reported(RuntimeError) do
      dog.send(:watch)
    end
    assert_match(/Memory watchdog stopped \(RuntimeError\)/, @log.string)
  end

  test "every destination's job role has room under its cap for the limit" do
    Dir[Rails.root.join("config/deploy.*.yml").to_s].each do |path|
      job = YAML.safe_load(ERB.new(File.read(path)).result, aliases: true).dig("servers", "job") or next
      cap = job.dig("options", "memory").to_s[/\A(\d+)([mg])\z/i] && $1.to_i * ($2.casecmp?("g") ? 1024 : 1)
      limit = job.dig("env", "clear", "JOB_MEMORY_LIMIT_MB")&.to_i || MemoryWatchdog::LIMIT_MB

      assert_operator cap.to_i, :>, limit, "#{File.basename(path)}: the kernel kills the job role before it restarts itself"
    end
  end

  private
    def grow_to(megabytes)
      @status.rewind
      @status.truncate(0)
      @status.write("Name:\truby\nVmPeak:\t#{megabytes * 2048} kB\nVmRSS:\t#{megabytes * 1024} kB\nThreads:\t40\n")
      @status.flush
    end

    def watchdog(status: @status.path)
      MemoryWatchdog.new(limit_mb: 1_500, status: status, restart: -> { @restarts << Time.current })
    end

    def claim(queue, pid: Process.pid, hostname: Socket.gethostname)
      process = SolidQueue::Process.create!(kind: "Worker", name: "worker-#{SecureRandom.hex(4)}", pid: pid, hostname: hostname, last_heartbeat_at: Time.current)
      job = SolidQueue::Job.create!(queue_name: queue, class_name: "ApplicationJob", arguments: {})
      SolidQueue::ClaimedExecution.create!(job: job, process: process)
    end

    def with_env(values)
      saved = values.keys.to_h { [ it, ENV[it] ] }
      values.each { |name, value| ENV[name] = value }
      yield
    ensure
      saved.each { |name, value| ENV[name] = value }
    end
end
