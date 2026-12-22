# How the suite's tests share the CPUs (test_helper.rb). With work stealing,
# a worker that dies mid-run (killed, out of memory, exec'd) leaves its queue
# to the others, so the run reaches the end, reports the test it was on as
# "result not reported" and fails, rather than waiting on that queue for ever
# (Dec 10 2026: two dead workers held a PostgreSQL run for 2 h 20 m).
#
# In a memory-capped Linux cgroup (e.g. a 4 GiB memory.high worker scope on a
# 24-core host), forking :number_of_processors workers pushes RSS past
# memory.high into silent kernel reclaim throttling. Clamp the default worker
# count to the cgroup's memory ceiling, and honor AGY_TEST_LOCK (non-blocking
# flock) so a second overlapping test suite fails fast instead of thrashing.
#
# Which worker runs a test, and so what ran before it there, changes from run
# to run; a failing test says which worker it ran on, to read beside the run's
# seed ("Run options"). Small or serial runs have no workers and say nothing.
require "etc"
require "fileutils"

module ParallelWorkers
  BYTES_PER_WORKER = 750 * 1024 * 1024
  HEADROOM_BYTES = 1024 * 1024 * 1024

  class SlotBusy < StandardError; end

  class << self
    attr_accessor :worker

    def apply(test_case)
      acquire_slot_lock!
      test_case.parallelize(workers: worker_count, work_stealing: true)
      test_case.parallelize_setup { |worker| self.worker = worker }
      test_case.prepend(NamesWorker)
    end

    def worker_count(env: ENV, nproc: Etc.nprocessors, cgroup_bytes: cgroup_memory_limit_bytes)
      explicit = env["PARALLEL_WORKERS"].to_s.strip
      return explicit.to_i if explicit.match?(/\A[1-9]\d*\z/)
      return :number_of_processors unless cgroup_bytes && cgroup_bytes.positive?

      budget = [ cgroup_bytes - HEADROOM_BYTES, BYTES_PER_WORKER ].max
      cap = [ budget / BYTES_PER_WORKER, 1 ].max
      [ nproc, cap ].min
    end

    def cgroup_memory_limit_bytes(proc_cgroup: "/proc/self/cgroup", sys_root: "/sys/fs/cgroup")
      return nil unless File.readable?(proc_cgroup)

      line = File.readlines(proc_cgroup, chomp: true).find { it.start_with?("0::") }
      return nil unless line

      rel = line.delete_prefix("0::")
      dir = File.join(sys_root, rel)
      limits = %w[memory.high memory.max].filter_map do |name|
        path = File.join(dir, name)
        next unless File.readable?(path)
        raw = File.read(path).strip
        raw.match?(/\A\d+\z/) ? raw.to_i : nil
      end
      limits.min
    rescue SystemCallError
      nil
    end

    def acquire_slot_lock!(env: ENV)
      path = env["AGY_TEST_LOCK"].to_s.strip
      return nil if path.empty?

      FileUtils.mkdir_p(File.dirname(path))
      file = File.open(path, File::RDWR | File::CREAT, 0o600)
      unless file.flock(File::LOCK_EX | File::LOCK_NB)
        holder = file.read.strip.presence || "unknown"
        file.close
        raise SlotBusy, "Another test run is active in this worker (lock: #{path}, PID #{holder}). Wait for it to finish before starting a second suite."
      end
      file.truncate(0)
      file.write("#{Process.pid}\n")
      file.flush
      @slot_lock = file
    end
  end

  module NamesWorker
    def run
      super.tap do |result|
        warn "\n#{result.class_name}##{result.name} failed on worker #{ParallelWorkers.worker}" if ParallelWorkers.worker && !result.passed? && !result.skipped?
      end
    end
  end
end
