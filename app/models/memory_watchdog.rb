# The job role's one process (config/job_role.rb) only grows: Ruby seldom
# hands memory back, so a big mail read or a long call leaves it bigger for
# good, and at the container's cap the kernel kills it mid-job. So it watches
# its own size, and past JOB_MEMORY_LIMIT_MB waits until no call an agent
# waits on and no phone call runs in it, then stops itself. Docker starts it
# again (restart: unless-stopped) and Solid Queue's supervisor hands back the
# jobs it held.
class MemoryWatchdog
  LIMIT_MB = 1500
  EVERY = 30.seconds
  # A process just started is still loading the app: its size says nothing yet.
  SETTLE = 10.minutes
  # Never cut short by a restart: a call an agent waits on, and a phone call.
  UNINTERRUPTED = %w[ calls voice ].freeze
  STATUS = "/proc/self/status"

  class << self
    def start
      @current ||= new.start
    end

    def stop
      @current&.stop
      @current = nil
    end
  end

  attr_reader :limit_mb

  def initialize(limit_mb: ENV.fetch("JOB_MEMORY_LIMIT_MB", LIMIT_MB).to_i, status: STATUS, every: EVERY, settle: SETTLE,
    restart: -> { Process.kill("TERM", Process.pid) })
    @limit_mb, @status, @every, @settle, @restart = limit_mb, status, every, settle, restart
    @stopped = Concurrent::Event.new
  end

  def start
    @thread ||= Thread.new { watch }
    self
  end

  def stop
    @stopped.set
    @thread&.join(2)
  end

  # One look. True once it has asked the process to stop.
  def check
    size = size_mb
    unless size && size > limit_mb
      @over_since = nil
      return false
    end

    @over_since ||= Time.current
    return false if busy?

    Rails.logger.warn("Memory watchdog: the job role is at #{size} MB, over its #{limit_mb} MB; " \
      "restarting after waiting #{(Time.current - @over_since).round} s for calls to finish")
    @restart.call
    true
  end

  private
    def watch
      return if @stopped.wait(@settle)
      until @stopped.wait(@every)
        break if check
      end
    rescue StandardError => error
      Rails.logger.error("Memory watchdog stopped (#{error.class.name})")
      Rails.error.report(error, handled: true)
    end

    # What the kernel counts as this process's, in MB; nil where there is no /proc.
    def size_mb
      File.read(@status)[/^VmRSS:\s+(\d+) kB/, 1]&.to_i&./(1024)
    rescue Errno::ENOENT
      nil
    end

    def busy?
      Rails.application.executor.wrap do
        SolidQueue::ClaimedExecution.joins(:job, :process)
          .where(SolidQueue::Job.table_name => { queue_name: UNINTERRUPTED })
          .where(SolidQueue::Process.table_name => { pid: Process.pid, hostname: Socket.gethostname })
          .exists?
      end
    end
end
