require "test_helper"

class ParallelWorkersTest < ActiveSupport::TestCase
  test "worker_count caps default workers to cgroup memory ceiling on high-core hosts" do
    gib = 1024 * 1024 * 1024
    assert_equal 4, ParallelWorkers.worker_count(env: {}, nproc: 24, cgroup_bytes: 4 * gib)
    assert_equal 1, ParallelWorkers.worker_count(env: {}, nproc: 24, cgroup_bytes: 2 * gib)
    assert_equal 24, ParallelWorkers.worker_count(env: {}, nproc: 24, cgroup_bytes: 32 * gib)
    assert_equal :number_of_processors, ParallelWorkers.worker_count(env: {}, nproc: 24, cgroup_bytes: nil)
    assert_equal 6, ParallelWorkers.worker_count(env: { "PARALLEL_WORKERS" => "6" }, nproc: 24, cgroup_bytes: 4 * gib)
  end

  test "cgroup_memory_limit_bytes chooses the lower of memory.high and memory.max" do
    Dir.mktmpdir do |dir|
      proc_file = File.join(dir, "cgroup")
      File.write(proc_file, "0::/test.scope\n")
      cg_dir = File.join(dir, "sys", "test.scope")
      FileUtils.mkdir_p(cg_dir)
      File.write(File.join(cg_dir, "memory.high"), "4294967296\n")
      File.write(File.join(cg_dir, "memory.max"), "6442450944\n")

      assert_equal 4_294_967_296, ParallelWorkers.cgroup_memory_limit_bytes(proc_cgroup: proc_file, sys_root: File.join(dir, "sys"))

      File.write(File.join(cg_dir, "memory.high"), "max\n")
      assert_equal 6_442_450_944, ParallelWorkers.cgroup_memory_limit_bytes(proc_cgroup: proc_file, sys_root: File.join(dir, "sys"))
    end
  end

  test "acquire_slot_lock! fails fast when AGY_TEST_LOCK is already held" do
    Dir.mktmpdir do |dir|
      lock_path = File.join(dir, "worker.lock")
      held = File.open(lock_path, File::RDWR | File::CREAT, 0o600)
      assert held.flock(File::LOCK_EX | File::LOCK_NB)
      held.write("12345\n")
      held.flush

      err = assert_raises(ParallelWorkers::SlotBusy) do
        ParallelWorkers.acquire_slot_lock!(env: { "AGY_TEST_LOCK" => lock_path })
      end
      assert_match(/PID 12345/, err.message)

      held.flock(File::LOCK_UN)
      held.close

      acquired = ParallelWorkers.acquire_slot_lock!(env: { "AGY_TEST_LOCK" => lock_path })
      assert_kind_of File, acquired
      acquired.flock(File::LOCK_UN)
      acquired.close
    end
  end
end
